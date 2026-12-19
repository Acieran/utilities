#!/usr/bin/env python3
"""Обёртка фонового воркера задач.

Всё, что связано с GitHub, делает этот процесс: читает очередь issue, ставит
метки, комментирует, клонирует репозиторий, коммитит, пушит ветку и открывает PR.
Агент (worker-agent, DSH headless) живёт в отдельном контейнере без токена и
работает только с файлами задания в общем томе /jobs.

Очередь: приватный репозиторий, issue с меткой queue:ready. Статусы:
queue:ready -> queue:wip -> queue:done | queue:blocked; queue:manual не берётся.
State (SQLite) — источник правды для WIP и дневной квоты, метки — для людей.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import logging
import os
import random
import re
import shutil
import sqlite3
import string
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

log = logging.getLogger("worker")

LABEL_READY = "queue:ready"
LABEL_WIP = "queue:wip"
LABEL_DONE = "queue:done"
LABEL_BLOCKED = "queue:blocked"
LABEL_MANUAL = "queue:manual"
LABEL_NEEDS_BROWSER = "needs:browser"
LABEL_TYPE_CODE = "type:code"

MAX_COMMENT = 50_000
MAX_BODY_IN_PROMPT = 20_000

SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("github token", re.compile(r"gh[pousr]_[A-Za-z0-9]{20,}")),
    ("fine-grained github token", re.compile(r"github_pat_[A-Za-z0-9_]{20,}")),
    ("api key sk-", re.compile(r"sk-[A-Za-z0-9_-]{20,}")),
    ("aws key", re.compile(r"AKIA[0-9A-Z]{16}")),
    ("private key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    (
        "секрет в присваивании",
        re.compile(r"(?i)\b(?:password|passwd|api[_-]?key|secret|token)\s*[:=]\s*\S{4,}"),
    ),
]


# ---------------------------------------------------------------------------
# конфигурация
# ---------------------------------------------------------------------------


def _env(name: str, default: str = "") -> str:
    return os.environ.get(name, default) or default


def _env_int(name: str, default: int) -> int:
    try:
        return int(_env(name, str(default)))
    except ValueError:
        return default


def _env_bool(name: str, default: bool = False) -> bool:
    return _env(name, "1" if default else "0").strip().lower() in ("1", "true", "yes", "on")


@dataclass
class Config:
    repo: str
    token: str
    state_dir: Path
    jobs_dir: Path
    repo_dir: Path
    poll_seconds: int
    max_tasks_per_day: int
    task_timeout: int
    code_enabled: bool
    dry_run: bool
    once: bool
    kuma_push_url: str
    bark_url: str
    bark_key: str
    api_base: str = "https://api.github.com"


def load_config(args: argparse.Namespace) -> Config:
    return Config(
        repo=_env("WORKER_REPO", "Acieran/labs"),
        token=_env("WORKER_GH_TOKEN"),
        state_dir=Path(_env("WORKER_STATE_DIR", "/state")),
        jobs_dir=Path(_env("WORKER_JOBS_DIR", "/jobs")),
        repo_dir=Path(_env("WORKER_REPO_DIR", "/repo")),
        poll_seconds=_env_int("WORKER_POLL_SECONDS", 120),
        max_tasks_per_day=_env_int("WORKER_MAX_TASKS_PER_DAY", 6),
        task_timeout=_env_int("WORKER_TASK_TIMEOUT_SECONDS", 1200),
        code_enabled=_env_bool("WORKER_CODE_ENABLED", False),
        dry_run=bool(args.dry_run) or _env_bool("WORKER_DRY_RUN", False),
        once=bool(args.once),
        kuma_push_url=_env("WORKER_KUMA_PUSH_URL"),
        bark_url=_env("WORKER_BARK_URL", "http://bark-server:8080/push"),
        bark_key=_env("BARK_DEVICE_KEY"),
        api_base=_env("WORKER_GITHUB_API", "https://api.github.com"),
    )


# ---------------------------------------------------------------------------
# секреты
# ---------------------------------------------------------------------------


def find_secret(text: str) -> str | None:
    """Возвращает название найденного секрета, не сам секрет."""
    for name, pattern in SECRET_PATTERNS:
        if pattern.search(text or ""):
            return name
    return None


def redact(text: str, known: tuple[str, ...] = ()) -> str:
    out = text or ""
    for value in known:
        if value and len(value) >= 8:
            out = out.replace(value, "[REDACTED]")
    for _, pattern in SECRET_PATTERNS:
        out = pattern.sub("[REDACTED]", out)
    return out


# ---------------------------------------------------------------------------
# GitHub API
# ---------------------------------------------------------------------------


class GitHubError(RuntimeError):
    pass


class GitHub:
    def __init__(self, repo: str, token: str, api_base: str = "https://api.github.com"):
        self.repo = repo
        self.token = token
        self.api = api_base.rstrip("/")

    def _request(self, method: str, path: str, body: Any = None, timeout: int = 20) -> Any:
        if not self.token:
            raise GitHubError("WORKER_GH_TOKEN не задан")
        url = self.api + path
        data = json.dumps(body).encode("utf-8") if body is not None else None
        request = urllib.request.Request(url, data=data, method=method)
        request.add_header("Authorization", f"Bearer {self.token}")
        request.add_header("Accept", "application/vnd.github+json")
        request.add_header("X-GitHub-Api-Version", "2022-11-28")
        if body is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, timeout=timeout) as response:
                raw = response.read().decode("utf-8", errors="replace")
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as exc:
            detail = exc.read().decode("utf-8", errors="replace")[:300]
            raise GitHubError(f"{method} {path}: HTTP {exc.code}: {detail}") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise GitHubError(f"{method} {path}: {exc}") from exc

    # --- issue -----------------------------------------------------------

    def _issues(self, label: str, per_page: int = 50) -> list[dict[str, Any]]:
        query = urllib.parse.urlencode(
            {
                "state": "open",
                "labels": label,
                "per_page": str(per_page),
                "sort": "created",
                "direction": "asc",
            }
        )
        items = self._request("GET", f"/repos/{self.repo}/issues?{query}") or []
        return [it for it in items if "pull_request" not in it]

    def ready_issues(self) -> list[dict[str, Any]]:
        out = []
        for issue in self._issues(LABEL_READY):
            labels = {lab["name"] for lab in issue.get("labels", [])}
            if LABEL_MANUAL in labels or LABEL_WIP in labels:
                continue
            out.append(issue)
        return out

    def wip_issues(self) -> list[dict[str, Any]]:
        return self._issues(LABEL_WIP)

    def comments(self, number: int, limit: int = 5) -> list[dict[str, Any]]:
        items = self._request(
            "GET", f"/repos/{self.repo}/issues/{number}/comments?per_page={limit}"
        ) or []
        return items[-limit:]

    def add_label(self, number: int, label: str) -> None:
        self._request(
            "POST",
            f"/repos/{self.repo}/issues/{number}/labels",
            {"labels": [label]},
        )

    def remove_label(self, number: int, label: str) -> None:
        quoted = urllib.parse.quote(label, safe="")
        try:
            self._request(
                "DELETE", f"/repos/{self.repo}/issues/{number}/labels/{quoted}"
            )
        except GitHubError as exc:
            if "HTTP 404" not in str(exc):
                raise

    def comment(self, number: int, body: str) -> None:
        self._request(
            "POST", f"/repos/{self.repo}/issues/{number}/comments", {"body": body}
        )

    def create_pr(self, *, title: str, head: str, base: str, body: str) -> str:
        data = self._request(
            "POST",
            f"/repos/{self.repo}/pulls",
            {"title": title, "head": head, "base": base, "body": body},
        )
        return str((data or {}).get("html_url") or "")

    def repo_info(self) -> dict[str, Any]:
        return self._request("GET", f"/repos/{self.repo}") or {}


# ---------------------------------------------------------------------------
# state
# ---------------------------------------------------------------------------

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
    issue       INTEGER PRIMARY KEY,
    run_id      TEXT NOT NULL,
    status      TEXT NOT NULL,
    started_at  TEXT NOT NULL,
    lease_until TEXT NOT NULL,
    branch      TEXT,
    pr_url      TEXT
);
CREATE TABLE IF NOT EXISTS quota (
    day   TEXT PRIMARY KEY,
    count INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""


class State:
    def __init__(self, path: Path) -> None:
        self.conn = sqlite3.connect(str(path), check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.executescript(SCHEMA)
        self.conn.commit()

    def close(self) -> None:
        self.conn.close()

    def start(self, issue: int, run_id: str, branch: str, lease_until: str) -> None:
        now = datetime.now(timezone.utc).isoformat()
        self.conn.execute(
            "INSERT OR REPLACE INTO jobs(issue, run_id, status, started_at, lease_until, branch)"
            " VALUES(?,?,?,?,?,?)",
            (issue, run_id, "running", now, lease_until, branch),
        )
        self.conn.commit()

    def finish(self, issue: int, status: str, pr_url: str = "") -> None:
        self.conn.execute(
            "UPDATE jobs SET status=?, pr_url=? WHERE issue=?", (status, pr_url, issue)
        )
        self.conn.commit()

    def running(self) -> list[dict[str, Any]]:
        return [
            dict(r)
            for r in self.conn.execute("SELECT * FROM jobs WHERE status='running'")
        ]

    def quota_for(self, day: str) -> int:
        row = self.conn.execute("SELECT count FROM quota WHERE day=?", (day,)).fetchone()
        return int(row["count"]) if row else 0

    def quota_add(self, day: str) -> int:
        self.conn.execute(
            "INSERT INTO quota(day, count) VALUES(?, 1)"
            " ON CONFLICT(day) DO UPDATE SET count=count+1",
            (day,),
        )
        self.conn.commit()
        return self.quota_for(day)

    def set_meta(self, key: str, value: str) -> None:
        self.conn.execute(
            "INSERT INTO meta(key, value) VALUES(?,?)"
            " ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (key, value),
        )
        self.conn.commit()

    def get_meta(self, key: str) -> str | None:
        row = self.conn.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return str(row["value"]) if row else None


# ---------------------------------------------------------------------------
# git и задания
# ---------------------------------------------------------------------------


def run_git(args: list[str], cwd: Path | None = None, check: bool = True, timeout: int = 120) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=str(cwd) if cwd else None,
        capture_output=True,
        text=True,
        timeout=timeout,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
    )
    if check and proc.returncode != 0:
        raise RuntimeError(f"git {' '.join(args)}: {proc.stderr.strip()[:400]}")
    return proc.stdout


def repo_url(repo: str, token: str) -> str:
    return f"https://x-access-token:{token}@github.com/{repo}.git"


def ensure_repo(cfg: Config) -> Path:
    path = cfg.repo_dir / "labs"
    url = repo_url(cfg.repo, cfg.token)
    if not (path / ".git").exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists():
            shutil.rmtree(path)
        run_git(["clone", "--quiet", url, str(path)], timeout=180)
    else:
        run_git(["-C", str(path), "remote", "set-url", "origin", url])
        run_git(["-C", str(path), "fetch", "--quiet", "--prune", "origin"], timeout=180)
    return path


def default_branch(repo_path: Path) -> str:
    out = run_git(
        ["-C", str(repo_path), "symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
        check=False,
    )
    return out.strip().split("/")[-1] if out.strip() else "main"


def export_tree(repo_path: Path, dest: Path) -> None:
    """Копия файлов main в каталог задания (без .git и без токена)."""
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    branch = default_branch(repo_path)
    archive = dest.parent / "tree.tar"
    run_git(["-C", str(repo_path), "archive", f"origin/{branch}", "-o", str(archive)])
    subprocess.run(["tar", "-xf", str(archive), "-C", str(dest)], check=True)
    archive.unlink(missing_ok=True)


def finalize_code(cfg: Config, repo_path: Path, job_dir: Path, issue: int, run_id: str) -> tuple[str, str]:
    """Коммит изменений из задания, push ветки и PR. Возвращает (branch, pr_url)."""
    branch = f"task/{issue}-{run_id}"
    base = default_branch(repo_path)
    worktree = cfg.repo_dir / f"wt-{issue}-{run_id}"
    if worktree.exists():
        shutil.rmtree(worktree)
    run_git(["-C", str(repo_path), "worktree", "add", "--detach", str(worktree), f"origin/{base}"])
    try:
        subprocess.run(
            ["rsync", "-a", "--delete", "--exclude", ".git", f"{job_dir / 'repo'}/", f"{worktree}/"],
            check=True,
        )
        run_git(["-C", str(worktree), "add", "-A"])
        diff = run_git(["-C", str(worktree), "diff", "--cached"])
        if not diff.strip():
            raise RuntimeError("агент не изменил ни одного файла")
        found = find_secret(diff)
        if found:
            raise RuntimeError(f"в изменениях найден секрет ({found}) — PR не создаю")
        run_git(["-C", str(worktree), "checkout", "-b", branch])
        env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "worker",
            "GIT_AUTHOR_EMAIL": "worker@localhost",
            "GIT_COMMITTER_NAME": "worker",
            "GIT_COMMITTER_EMAIL": "worker@localhost",
        }
        subprocess.run(
            ["git", "-C", str(worktree), "commit", "-m", f"task #{issue}: изменения из воркера"],
            check=True,
            capture_output=True,
            text=True,
            env=env,
        )
        push = subprocess.run(
            ["git", "-C", str(worktree), "push", repo_url(cfg.repo, cfg.token),
             f"HEAD:refs/heads/{branch}"],
            capture_output=True, text=True, timeout=180,
            env={**os.environ, "GIT_TERMINAL_PROMPT": "0"},
        )
        if push.returncode != 0:
            raise RuntimeError(f"git push: {redact(push.stderr, (cfg.token,))[:400]}")
    finally:
        subprocess.run(
            ["git", "-C", str(repo_path), "worktree", "remove", "--force", str(worktree)],
            capture_output=True, text=True,
        )
        subprocess.run(["git", "-C", str(repo_path), "worktree", "prune"],
                       capture_output=True, text=True)
    pr_url = GitHub(cfg.repo, cfg.token, cfg.api_base).create_pr(
        title=f"task #{issue}",
        head=branch,
        base=base,
        body=f"Результат фонового воркера по #{issue}.\n\nRefs #{issue}.",
    )
    return branch, pr_url


def build_prompt(issue: dict[str, Any], rules: str, comments: list[dict[str, Any]], code: bool) -> str:
    labels = ", ".join(lab["name"] for lab in issue.get("labels", []))
    body = (issue.get("body") or "")[:MAX_BODY_IN_PROMPT]
    parts = [
        f"# Задача #{issue.get('number')}: {issue.get('title', '')}",
        f"Метки: {labels}",
        "",
        "## Описание",
        body or "(пусто)",
    ]
    if comments:
        parts += ["", "## Комментарии к задаче"]
        for item in comments[-5:]:
            parts += [f"- {item.get('user', {}).get('login', '?')}: {(item.get('body') or '')[:3000]}"]
    parts += ["", "## Правила", rules]
    parts += [
        "",
        "## Рабочий каталог",
        "Файлы репозитория (если это кодовая задача) лежат в ./repo относительно текущего каталога."
        if code
        else "Это не кодовая задача: верни результат текстом в финальном сообщении.",
    ]
    return "\n".join(parts)[:60_000]


def wait_for_job(job_dir: Path, timeout: int) -> tuple[bool, int]:
    deadline = time.monotonic() + timeout + 90
    while time.monotonic() < deadline:
        if (job_dir / "done").exists():
            try:
                code = int((job_dir / "exit_code").read_text().strip() or "-1")
            except (OSError, ValueError):
                code = -1
            return True, code
        time.sleep(2)
    (job_dir / "cancel").write_text("timeout", encoding="utf-8")
    return False, 124


def read_job_output(job_dir: Path) -> str:
    result = (job_dir / "result.md").read_text(encoding="utf-8", errors="replace") \
        if (job_dir / "result.md").exists() else ""
    error = (job_dir / "error.log").read_text(encoding="utf-8", errors="replace") \
        if (job_dir / "error.log").exists() else ""
    text = result.strip() or f"(пустой ответ)\n\nstderr:\n{error[-3000:]}"
    return text[:MAX_COMMENT]


# ---------------------------------------------------------------------------
# уведомления и heartbeat
# ---------------------------------------------------------------------------


def send_bark(cfg: Config, title: str, body: str) -> None:
    if not cfg.bark_key:
        return
    payload = {
        "device_key": cfg.bark_key,
        "title": title[:60],
        "body": body[:200],
        "group": "worker",
        "level": "active",
    }
    try:
        request = urllib.request.Request(
            cfg.bark_url,
            data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            response.read()
    except Exception as exc:  # noqa: BLE001 - уведомление не должно ронять воркер
        log.warning("bark: %s", exc)


def heartbeat_once(url: str) -> None:
    if not url:
        return
    sep = "&" if "?" in url else "?"
    target = f"{url}{sep}status=up&msg=OK&ping="
    try:
        with urllib.request.urlopen(target, timeout=5) as response:
            response.read()
    except Exception as exc:  # noqa: BLE001
        log.debug("heartbeat: %s", exc)


def start_heartbeat(url: str) -> None:
    if not url:
        log.warning("WORKER_KUMA_PUSH_URL не задан — dead-man's-switch выключен")
        return

    def loop() -> None:
        while True:
            heartbeat_once(url)
            time.sleep(30)

    threading.Thread(target=loop, name="heartbeat", daemon=True).start()


# ---------------------------------------------------------------------------
# обработка одной задачи
# ---------------------------------------------------------------------------


class Worker:
    def __init__(self, cfg: Config) -> None:
        self.cfg = cfg
        self.state = State(cfg.state_dir / "state.db")
        self.gh = GitHub(cfg.repo, cfg.token, cfg.api_base)
        self.rules_path = Path("/app/WORKER.md")

    # --- служебное -------------------------------------------------------

    def comment(self, number: int, body: str) -> None:
        text = redact(body, (self.cfg.token,))
        self.gh.comment(number, text[:MAX_COMMENT])

    def block(self, number: int, reason: str) -> None:
        for label in (LABEL_WIP, LABEL_READY):
            self.gh.remove_label(number, label)
        self.gh.add_label(number, LABEL_BLOCKED)
        self.comment(
            number,
            f"⚠️ Задача не выполнена: {reason}\n\n"
            f"Верни метку `{LABEL_READY}`, когда исправишь/уточнишь задачу.",
        )
        self.state.finish(number, "blocked")
        send_bark(self.cfg, f"worker: #{number} blocked", reason)
        log.warning("issue #%s blocked: %s", number, reason)

    def reconcile(self) -> None:
        """После рестарта: всё, что висит в wip, вернуть в blocked."""
        try:
            wip = self.gh.wip_issues()
        except GitHubError as exc:
            log.error("reconcile: %s", exc)
            return
        for issue in wip:
            number = int(issue["number"])
            try:
                self.block(number, "воркер перезапустился во время выполнения")
            except GitHubError as exc:
                log.error("reconcile #%s: %s", number, exc)
        for row in self.state.running():
            self.state.finish(int(row["issue"]), "blocked")

    # --- цикл ------------------------------------------------------------

    def process_one(self) -> bool:
        active = self.state.running()
        if active:
            log.warning("есть активная задача #%s — пропускаю цикл", active[0]["issue"])
            return False

        today = datetime.now(timezone.utc).date().isoformat()
        if self.state.quota_for(today) >= self.cfg.max_tasks_per_day:
            log.info("дневная квота %s исчерпана (%s)", today, self.cfg.max_tasks_per_day)
            return False

        issues = self.gh.ready_issues()
        if not issues:
            return False
        issue = issues[0]
        number = int(issue["number"])
        title = str(issue.get("title") or "")
        labels = {lab["name"] for lab in issue.get("labels", [])}

        if self.cfg.dry_run:
            log.info("[dry-run] взял бы #%s: %s (метки: %s)", number, title, ", ".join(sorted(labels)))
            return False
        if LABEL_NEEDS_BROWSER in labels:
            # Браузерные задачи не для VPS: переводим в ручную очередь.
            self.gh.add_label(number, LABEL_MANUAL)
            for label in (LABEL_READY, LABEL_WIP):
                self.gh.remove_label(number, label)
            self.comment(
                number,
                "🖐 Нужен браузер (Chrome/CDP) — такая задача выполняется на домашнем DSH. "
                "Метка `queue:manual`.",
            )
            return False
        if LABEL_TYPE_CODE in labels and not self.cfg.code_enabled:
            self.gh.add_label(number, LABEL_BLOCKED)
            self.gh.remove_label(number, LABEL_READY)
            self.comment(number, "⚠️ Кодовые задачи выключены (`WORKER_CODE_ENABLED=0`).")
            return False
        secret = find_secret(title + "\n" + (issue.get("body") or ""))
        if secret:
            self.gh.add_label(number, LABEL_BLOCKED)
            self.gh.remove_label(number, LABEL_READY)
            self.comment(number, f"⚠️ В задаче похоже на секрет ({secret}). Убери его и верни `{LABEL_READY}`.")
            return False

        run_id = "".join(random.choices(string.ascii_lowercase + string.digits, k=6))
        branch = f"task/{number}-{run_id}"
        lease = datetime.fromtimestamp(
            time.time() + self.cfg.task_timeout + 300, tz=timezone.utc
        ).isoformat()

        # Сначала фиксируем намерение локально, потом метки.
        self.state.start(number, run_id, branch, lease)
        self.state.quota_add(today)
        self.gh.add_label(number, LABEL_WIP)
        self.gh.remove_label(number, LABEL_READY)
        self.comment(
            number,
            f"🤖 Взял в работу: run `{run_id}`, таймаут {self.cfg.task_timeout // 60} мин. "
            "Результат появится здесь.",
        )

        job_dir = self.cfg.jobs_dir / f"{number}-{run_id}"
        try:
            job_dir.mkdir(parents=True, exist_ok=True)
            if job_dir.exists():
                for child in job_dir.iterdir():
                    if child.is_dir():
                        shutil.rmtree(child)
                    else:
                        child.unlink()
            comments = self.gh.comments(number)
            comment_text = "\n".join((item.get("body") or "") for item in comments)
            comment_secret = find_secret(comment_text)
            if comment_secret:
                self.block(number, f"в комментариях похоже на секрет ({comment_secret})")
                return True
            rules = self.rules_path.read_text(encoding="utf-8") if self.rules_path.exists() else ""
            prompt = build_prompt(issue, rules, comments, code=LABEL_TYPE_CODE in labels)
            (job_dir / "task.md").write_text(prompt, encoding="utf-8")

            if LABEL_TYPE_CODE in labels:
                repo_path = ensure_repo(self.cfg)
                export_tree(repo_path, job_dir / "repo")

            ok, code = wait_for_job(job_dir, self.cfg.task_timeout)
            if not ok:
                self.block(number, f"таймаут {self.cfg.task_timeout // 60} мин")
                return True
            if code != 0:
                tail = redact(read_job_output(job_dir), (self.cfg.token,))[:1500]
                self.block(number, f"агент завершился с кодом {code}. Хвост вывода:\n\n{tail}")
                return True

            result = redact(read_job_output(job_dir), (self.cfg.token,))
            if LABEL_TYPE_CODE in labels:
                repo_path = ensure_repo(self.cfg)
                try:
                    branch_name, pr_url = finalize_code(
                        self.cfg, repo_path, job_dir, number, run_id
                    )
                except Exception as exc:  # noqa: BLE001 - любая ошибка git -> blocked
                    self.block(number, redact(str(exc), (self.cfg.token,))[:500])
                    return True
                self.comment(number, f"✅ PR: {pr_url}\n\n{result}")
                for label in (LABEL_WIP, LABEL_READY):
                    self.gh.remove_label(number, label)
                self.gh.add_label(number, LABEL_DONE)
                self.state.finish(number, "done", pr_url)
                send_bark(self.cfg, f"worker: #{number} готов", f"PR: {pr_url}")
                log.info("issue #%s done -> %s", number, pr_url)
            else:
                self.comment(number, result)
                for label in (LABEL_WIP, LABEL_READY):
                    self.gh.remove_label(number, label)
                self.gh.add_label(number, LABEL_DONE)
                self.state.finish(number, "done")
                send_bark(self.cfg, f"worker: #{number} готов", title)
                log.info("issue #%s done", number)
        except Exception as exc:  # noqa: BLE001 - воркер не должен падать от одной задачи
            log.exception("ошибка обработки #%s", number)
            try:
                self.block(number, redact(f"{type(exc).__name__}: {exc}", (self.cfg.token,))[:500])
            except Exception:  # noqa: BLE001
                log.exception("не смог пометить #%s как blocked", number)
        finally:
            shutil.rmtree(job_dir, ignore_errors=True)
        return True


# ---------------------------------------------------------------------------
# точка входа
# ---------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Фоновый воркер задач")
    parser.add_argument("--once", action="store_true", help="обработать один цикл и выйти")
    parser.add_argument("--dry-run", action="store_true", help="показать, что взял бы, ничего не меняя")
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
    )
    cfg = load_config(args)
    if not cfg.token:
        log.error("WORKER_GH_TOKEN не задан")
        return 2

    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    cfg.jobs_dir.mkdir(parents=True, exist_ok=True)
    cfg.repo_dir.mkdir(parents=True, exist_ok=True)

    lock_file = None
    if not cfg.dry_run:
        lock_file = (cfg.state_dir / "worker.lock").open("w")
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log.error("воркер уже запущен (lock %s)", cfg.state_dir / "worker.lock")
            return 3

    worker = Worker(cfg)
    start_heartbeat(cfg.kuma_push_url)
    if not cfg.dry_run:
        worker.reconcile()

    while True:
        try:
            worker.process_one()
        except Exception:  # noqa: BLE001 - цикл должен жить
            log.exception("ошибка цикла")
        if cfg.once:
            break
        time.sleep(cfg.poll_seconds)
    return 0


if __name__ == "__main__":
    sys.exit(main())

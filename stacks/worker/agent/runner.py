#!/usr/bin/env python3
"""Один job для worker-agent: DSH headless с сохранением сессии.

Читает из job-каталога task.md, workspace и session_id; запускает DSH в
workspace, разбирает NDJSON (`session`, `error`, `final`), пишет result.md,
error.log, session_id, exit_code и done.

`--json` нужен, чтобы узнать session id нового сеанса; `--session-id`
продолжает существующий диалог. Промпт передаётся через stdin, не через argv.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
from pathlib import Path


def _write(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")


def _kill(proc: subprocess.Popen[str]) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError, OSError):
        try:
            proc.kill()
        except OSError:
            pass


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print("usage: runner.py <job_dir>", file=sys.stderr)
        return 2
    job_dir = Path(argv[1]).resolve()
    workspace = Path((job_dir / "workspace").read_text(encoding="utf-8").strip())
    jobs_root = Path(os.environ.get("JOBS_DIR", "/jobs")).resolve()
    if not workspace.resolve().is_relative_to(jobs_root):
        _write(job_dir / "error.log", f"workspace вне {jobs_root}: {workspace}\n")
        _write(job_dir / "exit_code", "2")
        _write(job_dir / "done", "")
        return 2
    workspace.mkdir(parents=True, exist_ok=True)

    session_id = ""
    session_file = job_dir / "session_id"
    if session_file.exists():
        session_id = session_file.read_text(encoding="utf-8", errors="replace").strip()
    task = (job_dir / "task.md").read_text(encoding="utf-8", errors="replace")
    timeout = int(os.environ.get("WORKER_TASK_TIMEOUT_SECONDS", "1200") or "1200")

    cmd = ["dsh", "--profile", "headless", "--json"]
    if session_id:
        cmd += ["--session-id", session_id]

    stdout = ""
    stderr = ""
    exit_code = 1
    try:
        proc = subprocess.Popen(
            cmd,
            cwd=str(workspace),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        try:
            stdout, stderr = proc.communicate(input=task, timeout=timeout)
            exit_code = int(proc.returncode or 0)
        except subprocess.TimeoutExpired:
            _kill(proc)
            stdout, stderr = proc.communicate()
            exit_code = 124
            stderr += f"\nrunner: таймаут {timeout} с\n"
    except FileNotFoundError:
        stderr = "runner: dsh не найден в PATH\n"
        exit_code = 127
    except Exception as exc:  # noqa: BLE001 - job должен завершиться файлами
        stderr = f"runner: {type(exc).__name__}: {exc}\n"
        exit_code = 1

    _write(job_dir / "events.jsonl", stdout)

    new_session_id = ""
    final_text: str | None = None
    error_text = ""
    for line in stdout.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        kind = event.get("type")
        if kind == "session" and event.get("sessionId"):
            new_session_id = str(event["sessionId"])
        elif kind == "final":
            final_text = str(event.get("text") or "")
        elif kind == "error":
            error_text = str(event.get("message") or "")

    if error_text:
        stderr += f"\ndsh: {error_text}\n"
    if exit_code == 0 and final_text is None:
        exit_code = 1
        stderr += "\nrunner: DSH завершился без final-события\n"

    if new_session_id:
        _write(job_dir / "session_id", new_session_id)
    # При ошибке result.md может быть пустым — wrapper возьмёт error.log.
    _write(job_dir / "result.md", final_text if final_text is not None else "")
    _write(job_dir / "error.log", stderr)
    _write(job_dir / "exit_code", str(exit_code))
    _write(job_dir / "done", "")
    return exit_code


if __name__ == "__main__":
    sys.exit(main(sys.argv))

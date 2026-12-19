"""Тесты фонового воркера (без сети и без Docker)."""

from __future__ import annotations

import importlib.util
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

WORKER_PY = Path(__file__).resolve().parents[1] / "stacks/worker/worker/worker.py"
spec = importlib.util.spec_from_file_location("worker_module", WORKER_PY)
worker = importlib.util.module_from_spec(spec)
sys.modules["worker_module"] = worker
assert spec.loader is not None
spec.loader.exec_module(worker)


class FakeGitHub:
    def __init__(self, issues: list[dict]) -> None:
        self.issues = issues
        self.added: list[tuple[int, str]] = []
        self.removed: list[tuple[int, str]] = []
        self.comment_bodies: list[tuple[int, str]] = []
        self.prs: list[dict] = []

    def ready_issues(self):
        return self.issues

    def wip_issues(self):
        return []

    def comments(self, number, limit=5):
        return []

    def add_label(self, number, label):
        self.added.append((number, label))

    def remove_label(self, number, label):
        self.removed.append((number, label))

    def comment(self, number, body):
        self.comment_bodies.append((number, body))

    def create_pr(self, **kwargs):
        self.prs.append(kwargs)
        return "https://example/pr/1"


def issue(number=1, title="Задача", body="Найди 3 варианта", labels=("queue:ready",)):
    return {
        "number": number,
        "title": title,
        "body": body,
        "labels": [{"name": name} for name in labels],
    }


class SecretTests(unittest.TestCase):
    def test_detect_github_token(self) -> None:
        self.assertEqual(worker.find_secret("вот ghp_" + "A" * 30), "github token")

    def test_detect_key_assignment(self) -> None:
        self.assertIsNotNone(worker.find_secret("password=hunter2"))

    def test_plain_text_is_clean(self) -> None:
        self.assertIsNone(worker.find_secret("Нужно сравнить цены на SSD и написать отчёт"))

    def test_redact_known_and_patterns(self) -> None:
        token = "ghp_" + "B" * 30
        text = worker.redact(f"токен {token} и sk-" + "C" * 30, known=(token,))
        self.assertNotIn(token, text)
        self.assertNotIn("sk-" + "C" * 30, text)
        self.assertIn("[REDACTED]", text)


class PromptTests(unittest.TestCase):
    def test_prompt_contains_body_and_rules(self) -> None:
        text = worker.build_prompt(issue(), "ПРАВИЛА", [], code=False)
        self.assertIn("Найди 3 варианта", text)
        self.assertIn("ПРАВИЛА", text)
        self.assertIn("не кодовая", text)

    def test_code_prompt_mentions_repo(self) -> None:
        text = worker.build_prompt(issue(labels=("type:code",)), "", [], code=True)
        self.assertIn("./repo", text)


class StateTests(unittest.TestCase):
    def test_quota_and_jobs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state = worker.State(Path(tmp) / "state.db")
            try:
                self.assertEqual(state.quota_for("2026-12-13"), 0)
                self.assertEqual(state.quota_add("2026-12-13"), 1)
                self.assertEqual(state.quota_add("2026-12-13"), 2)
                state.start(7, "abc", "task/7-abc", "2030-01-01T00:00:00+00:00")
                self.assertEqual([r["issue"] for r in state.running()], [7])
                state.finish(7, "done")
                self.assertEqual(state.running(), [])
            finally:
                state.close()

    def test_meta(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state = worker.State(Path(tmp) / "state.db")
            try:
                state.set_meta("k", "v")
                self.assertEqual(state.get_meta("k"), "v")
            finally:
                state.close()


class WorkerFlowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.cfg = worker.Config(
            repo="Acieran/labs",
            token="ghp_" + "D" * 30,
            state_dir=root / "state",
            jobs_dir=root / "jobs",
            repo_dir=root / "repo",
            poll_seconds=1,
            max_tasks_per_day=6,
            task_timeout=5,
            code_enabled=False,
            dry_run=False,
            once=True,
            kuma_push_url="",
            bark_url="http://127.0.0.1:9/push",
            bark_key="",
        )
        self.cfg.state_dir.mkdir()
        self.cfg.jobs_dir.mkdir()
        self.cfg.repo_dir.mkdir()
        self.w = worker.Worker(self.cfg)
        self.w.rules_path = root / "WORKER.md"
        self.w.rules_path.write_text("ПРАВИЛА", encoding="utf-8")

    def tearDown(self) -> None:
        self.w.state.close()
        self.tmp.cleanup()

    def _agent_responds(self, result: str = "Готовый ответ") -> threading.Thread:
        def run() -> None:
            for _ in range(100):
                for job in self.cfg.jobs_dir.iterdir():
                    if (job / "task.md").exists() and not (job / "done").exists():
                        (job / "result.md").write_text(result, encoding="utf-8")
                        (job / "exit_code").write_text("0", encoding="utf-8")
                        (job / "done").write_text("", encoding="utf-8")
                        return
                time.sleep(0.05)

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread

    def test_research_task_flow(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        self._agent_responds("Итог: три варианта")
        self.assertTrue(self.w.process_one())
        self.assertIn((1, "queue:done"), fake.added)
        self.assertIn((1, "queue:wip"), fake.added)
        self.assertIn((1, "queue:ready"), fake.removed)
        self.assertTrue(any("три варианта" in body for _, body in fake.comment_bodies))
        self.assertEqual(self.w.state.running(), [])
        self.assertEqual(self.w.state.quota_for(worker.datetime.now(worker.timezone.utc).date().isoformat()), 1)

    def test_secret_issue_is_blocked_without_agent(self) -> None:
        fake = FakeGitHub([issue(body="token = ghp_" + "E" * 30)])
        self.w.gh = fake
        self.assertFalse(self.w.process_one())
        self.assertIn((1, "queue:blocked"), fake.added)
        self.assertIn((1, "queue:ready"), fake.removed)
        self.assertFalse(any(job for job in self.cfg.jobs_dir.iterdir()))
        self.assertFalse(any("ghp_" + "E" * 30 in body for _, body in fake.comment_bodies))

    def test_browser_task_moves_to_manual(self) -> None:
        fake = FakeGitHub([issue(labels=("queue:ready", "needs:browser"))])
        self.w.gh = fake
        self.assertFalse(self.w.process_one())
        self.assertIn((1, "queue:manual"), fake.added)
        self.assertIn((1, "queue:ready"), fake.removed)
        self.assertTrue(any("домашнем DSH" in body for _, body in fake.comment_bodies))

    def test_dry_run_changes_nothing(self) -> None:
        self.cfg.dry_run = True
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        self.w.cfg.dry_run = True
        self.assertFalse(self.w.process_one())
        self.assertEqual(fake.added, [])
        self.assertEqual(fake.comment_bodies, [])


if __name__ == "__main__":
    unittest.main()

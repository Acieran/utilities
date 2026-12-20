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
        self.comments_by_issue: dict[int, list[dict]] = {int(i["number"]): [] for i in issues}
        self._next_id = 1000

    def _find(self, number: int) -> dict | None:
        return next((i for i in self.issues if int(i["number"]) == number), None)

    @staticmethod
    def _labels(issue: dict) -> set[str]:
        return {lab["name"] for lab in issue.get("labels", [])}

    def _set_labels(self, issue: dict, labels: set[str]) -> None:
        issue["labels"] = [{"name": name} for name in sorted(labels)]

    def ready_issues(self):
        return [
            issue
            for issue in self.issues
            if "queue:ready" in self._labels(issue)
            and not ({"queue:manual", "queue:wip"} & self._labels(issue))
        ]

    def wip_issues(self):
        return [issue for issue in self.issues if "queue:wip" in self._labels(issue)]

    def issues_with_label(self, label: str):
        return [issue for issue in self.issues if label in self._labels(issue)]

    def comments(self, number, limit=None):
        items = sorted(self.comments_by_issue.get(number, []), key=lambda i: i["id"])
        return items[-limit:] if limit else items

    def add_label(self, number, label):
        self.added.append((number, label))
        issue = self._find(number)
        if issue:
            labels = self._labels(issue)
            labels.add(label)
            self._set_labels(issue, labels)

    def remove_label(self, number, label):
        self.removed.append((number, label))
        issue = self._find(number)
        if issue:
            labels = self._labels(issue)
            labels.discard(label)
            self._set_labels(issue, labels)

    def comment(self, number, body):
        self.comment_bodies.append((number, body))
        self._next_id += 1
        self.comments_by_issue.setdefault(number, []).append(
            {"id": self._next_id, "user": {"login": "worker"}, "body": body}
        )
        return self._next_id

    def add_user_comment(self, number: int, body: str, login: str = "user") -> int:
        self._next_id += 1
        self.comments_by_issue.setdefault(number, []).append(
            {"id": self._next_id, "user": {"login": login}, "body": body}
        )
        return self._next_id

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

    def test_code_prompt_mentions_working_dir(self) -> None:
        text = worker.build_prompt(issue(labels=("type:code",)), "", [], code=True)
        self.assertIn("текущем рабочем каталоге", text)

    def test_followup_prompt_contains_only_new_messages(self) -> None:
        text = worker.build_followup_prompt(
            issue(title="Research"),
            [
                {"id": 10, "user": {"login": "user"}, "body": "Уточни про цены"},
                {"id": 11, "user": {"login": "worker"}, "body": "старый ответ " + worker.BOT_MARKER},
            ],
            code=False,
        )
        self.assertIn("Продолжение", text)
        self.assertIn("Уточни про цены", text)
        self.assertNotIn("старый ответ", text)
        self.assertIn("одного диалога", text)

    def test_bot_comments_filtered(self) -> None:
        items = [
            {"id": 1, "body": "пользователь"},
            {"id": 2, "body": "бот " + worker.BOT_MARKER},
        ]
        self.assertEqual([i["id"] for i in worker.user_comments(items)], [1])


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

    def test_sessions_and_cursor(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            state = worker.State(Path(tmp) / "state.db")
            try:
                self.assertIsNone(state.session(7))
                state.save_session(7, "session-abc", "/jobs/sessions/7/workspace", 5)
                row = state.session(7)
                self.assertEqual(row["session_id"], "session-abc")
                self.assertEqual(row["last_comment_id"], 5)
                state.set_cursor(7, 9)
                self.assertEqual(state.session(7)["last_comment_id"], 9)
                state.save_session(7, "session-abc", "/jobs/sessions/7/workspace", 10)
                self.assertEqual(len(state.all_sessions()), 1)
                state.delete_session(7)
                self.assertIsNone(state.session(7))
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
            auto_continue=True,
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

    def _agent_responds(
        self, result: str = "Готовый ответ", session_id: str = "session-fake-1"
    ) -> threading.Thread:
        def run() -> None:
            for _ in range(200):
                runs = self.cfg.jobs_dir / "runs"
                if runs.exists():
                    for job in runs.iterdir():
                        if job.is_dir() and (job / "task.md").exists() and not (job / "done").exists():
                            if not (job / "session_id").read_text(encoding="utf-8").strip():
                                (job / "session_id").write_text(session_id, encoding="utf-8")
                            (job / "result.md").write_text(result, encoding="utf-8")
                            (job / "error.log").write_text("", encoding="utf-8")
                            (job / "exit_code").write_text("0", encoding="utf-8")
                            (job / "done").write_text("", encoding="utf-8")
                            return
                time.sleep(0.02)

        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        return thread

    def test_research_task_flow_saves_session(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        self._agent_responds("Итог: три варианта")
        self.assertTrue(self.w.process_one())
        self.assertIn((1, "queue:done"), fake.added)
        self.assertIn((1, "queue:wip"), fake.added)
        self.assertIn((1, "queue:ready"), fake.removed)
        self.assertTrue(any("три варианта" in body for _, body in fake.comment_bodies))
        self.assertTrue(all(worker.BOT_MARKER in body for _, body in fake.comment_bodies))
        self.assertEqual(self.w.state.running(), [])
        self.assertEqual(
            self.w.state.quota_for(worker.datetime.now(worker.timezone.utc).date().isoformat()), 1
        )
        session = self.w.state.session(1)
        self.assertEqual(session["session_id"], "session-fake-1")
        self.assertFalse(any((self.cfg.jobs_dir / "runs").iterdir()))

    def test_secret_issue_is_blocked_without_agent(self) -> None:
        fake = FakeGitHub([issue(body="token = ghp_" + "E" * 30)])
        self.w.gh = fake
        self.assertFalse(self.w.process_one())
        self.assertIn((1, "queue:blocked"), fake.added)
        self.assertIn((1, "queue:ready"), fake.removed)
        self.assertFalse((self.cfg.jobs_dir / "runs").exists())
        self.assertFalse(any("ghp_" + "E" * 30 in body for _, body in fake.comment_bodies))

    def test_browser_task_moves_to_manual(self) -> None:
        fake = FakeGitHub([issue(labels=("queue:ready", "needs:browser"))])
        self.w.gh = fake
        self.assertFalse(self.w.process_one())
        self.assertIn((1, "queue:manual"), fake.added)
        self.assertIn((1, "queue:ready"), fake.removed)
        self.assertTrue(any("домашнем DSH" in body for _, body in fake.comment_bodies))

    def test_dry_run_changes_nothing(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        self.cfg.dry_run = True
        self.assertFalse(self.w.process_one())
        self.assertEqual(fake.added, [])
        self.assertEqual(fake.comment_bodies, [])

    def test_followup_comment_auto_resumes_same_session(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        first = self._agent_responds("Первый ответ", "session-fake-1")
        self.assertTrue(self.w.process_one())
        first.join(timeout=2)
        self.assertEqual(self.w.state.session(1)["session_id"], "session-fake-1")
        cursor = self.w.state.session(1)["last_comment_id"]

        fake.add_user_comment(1, "А теперь подробнее про второй вариант")
        self.assertGreater(fake.comments_by_issue[1][-1]["id"], cursor)
        second = self._agent_responds("Второй ответ", "session-fake-1")
        self.assertTrue(self.w.process_one())
        second.join(timeout=2)
        self.assertEqual(self.w.state.session(1)["session_id"], "session-fake-1")
        self.assertTrue(any("Второй ответ" in body for _, body in fake.comment_bodies))
        self.assertFalse(any((self.cfg.jobs_dir / "runs").iterdir()))
        self.assertGreater(self.w.state.session(1)["last_comment_id"], cursor)

    def test_bot_comment_does_not_loop(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        first = self._agent_responds()
        self.assertTrue(self.w.process_one())
        first.join(timeout=2)
        fake.add_user_comment(1, "бот " + worker.BOT_MARKER, login="worker")
        self.assertFalse(self.w.process_one())

    def test_manual_ready_on_done_resumes_session(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        first = self._agent_responds("Первый ответ")
        self.assertTrue(self.w.process_one())
        first.join(timeout=2)
        fake.add_label(1, "queue:ready")
        second = self._agent_responds("Продолжение")
        self.assertTrue(self.w.process_one())
        second.join(timeout=2)
        self.assertEqual(self.w.state.session(1)["session_id"], "session-fake-1")
        self.assertTrue(any("Продолжение" in body for _, body in fake.comment_bodies))

    def test_comment_during_run_is_picked_next(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake

        def agent() -> None:
            for _ in range(300):
                runs = self.cfg.jobs_dir / "runs"
                if runs.exists():
                    for job in runs.iterdir():
                        if job.is_dir() and (job / "task.md").exists() and not (job / "done").exists():
                            if not (job / "session_id").read_text(encoding="utf-8").strip():
                                (job / "session_id").write_text("session-fake-1", encoding="utf-8")
                            fake.add_user_comment(1, "комментарий во время выполнения")
                            (job / "result.md").write_text("Первый ответ", encoding="utf-8")
                            (job / "error.log").write_text("", encoding="utf-8")
                            (job / "exit_code").write_text("0", encoding="utf-8")
                            (job / "done").write_text("", encoding="utf-8")
                            return
                time.sleep(0.02)

        threading.Thread(target=agent, daemon=True).start()
        self.assertTrue(self.w.process_one())
        # комментарий, пришедший во время первого запуска, не был в промпте,
        # но курсор остался до него — следующий цикл должен его подхватить
        second = self._agent_responds("Второй ответ")
        self.assertTrue(self.w.process_one())
        second.join(timeout=2)
        self.assertTrue(any("Второй ответ" in body for _, body in fake.comment_bodies))

    def test_secret_followup_blocks_once(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        first = self._agent_responds()
        self.assertTrue(self.w.process_one())
        first.join(timeout=2)
        fake.add_user_comment(1, "вот токен ghp_" + "F" * 30)
        self.assertFalse(self.w.process_one())
        self.assertTrue(any("похоже на секрет" in body for _, body in fake.comment_bodies))
        cursor = self.w.state.session(1)["last_comment_id"]
        self.assertFalse(self.w.process_one())
        self.assertEqual(self.w.state.session(1)["last_comment_id"], cursor)

    def test_auto_continue_can_be_disabled(self) -> None:
        fake = FakeGitHub([issue()])
        self.w.gh = fake
        first = self._agent_responds()
        self.assertTrue(self.w.process_one())
        first.join(timeout=2)
        self.w.cfg.auto_continue = False
        fake.add_user_comment(1, "продолжай")
        self.assertFalse(self.w.process_one())

    def test_session_missing_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            job = Path(tmp)
            (job / "error.log").write_text(
                'dsh: session "session-old" does not exist', encoding="utf-8"
            )
            self.assertTrue(worker.Worker._session_missing(job))
            (job / "error.log").write_text("другая ошибка", encoding="utf-8")
            self.assertFalse(worker.Worker._session_missing(job))


if __name__ == "__main__":
    unittest.main()

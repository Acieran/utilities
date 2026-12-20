"""Тесты runner.py с fake `dsh` (без Docker и без модели)."""

from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import unittest
from pathlib import Path

RUNNER_PY = Path(__file__).resolve().parents[1] / "stacks/worker/agent/runner.py"
spec = importlib.util.spec_from_file_location("runner_module", RUNNER_PY)
runner = importlib.util.module_from_spec(spec)
sys.modules["runner_module"] = runner
assert spec.loader is not None
spec.loader.exec_module(runner)


FAKE_DSH = """#!/bin/sh
# fake dsh: пишет аргументы/stdin/cwd и отдаёт NDJSON
mkdir -p "$FAKE_DSH_DEBUG"
printf '%s\\n' "$@" > "$FAKE_DSH_DEBUG/argv"
cat > "$FAKE_DSH_DEBUG/stdin"
pwd > "$FAKE_DSH_DEBUG/cwd"
sid="session-new-123"
prev=""
for a in "$@"; do
    if [ "$prev" = "--session-id" ]; then sid="$a"; fi
    prev="$a"
done
if [ "${FAKE_DSH_FAIL:-0}" = "1" ]; then
    printf '{"type":"session","sessionId":"%s","cwd":"%s"}\\n' "$sid" "$(pwd)"
    printf '{"type":"error","message":"fake failure"}\\n'
    echo "dsh: fake failure" >&2
    exit 1
fi
printf '{"type":"session","sessionId":"%s","cwd":"%s"}\\n' "$sid" "$(pwd)"
printf '{"type":"final","text":"Ответ fake"}\\n'
"""


class RunnerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        dsh = self.bin / "dsh"
        dsh.write_text(FAKE_DSH, encoding="utf-8")
        dsh.chmod(0o755)
        self.debug = self.root / "debug"
        self.old_env = os.environ.copy()
        os.environ["PATH"] = f"{self.bin}:{os.environ['PATH']}"
        os.environ["JOBS_DIR"] = str(self.root)
        os.environ["FAKE_DSH_DEBUG"] = str(self.debug)
        os.environ["WORKER_TASK_TIMEOUT_SECONDS"] = "5"
        self.job = self.root / "runs" / "1-abc"
        self.workspace = self.root / "sessions" / "1" / "workspace"
        self.job.mkdir(parents=True)
        self.workspace.mkdir(parents=True)
        (self.job / "task.md").write_text("Найди варианты", encoding="utf-8")
        (self.job / "workspace").write_text(str(self.workspace), encoding="utf-8")
        (self.job / "session_id").write_text("", encoding="utf-8")

    def tearDown(self) -> None:
        os.environ.clear()
        os.environ.update(self.old_env)
        self.tmp.cleanup()

    def test_new_session_reads_json_and_saves_session_id(self) -> None:
        code = runner.main(["runner.py", str(self.job)])
        self.assertEqual(code, 0)
        self.assertEqual((self.job / "result.md").read_text(encoding="utf-8"), "Ответ fake")
        self.assertEqual(
            (self.job / "session_id").read_text(encoding="utf-8").strip(), "session-new-123"
        )
        self.assertEqual((self.job / "exit_code").read_text(encoding="utf-8").strip(), "0")
        self.assertTrue((self.job / "done").exists())
        argv = (self.debug / "argv").read_text(encoding="utf-8").splitlines()
        self.assertIn("--profile", argv)
        self.assertIn("headless", argv)
        self.assertIn("--json", argv)
        self.assertNotIn("--session-id", argv)
        self.assertEqual((self.debug / "stdin").read_text(encoding="utf-8"), "Найди варианты")
        self.assertEqual(
            (self.debug / "cwd").read_text(encoding="utf-8").strip(), str(self.workspace)
        )

    def test_resume_passes_session_id(self) -> None:
        (self.job / "session_id").write_text("session-old-456", encoding="utf-8")
        code = runner.main(["runner.py", str(self.job)])
        self.assertEqual(code, 0)
        argv = (self.debug / "argv").read_text(encoding="utf-8").splitlines()
        idx = argv.index("--session-id")
        self.assertEqual(argv[idx + 1], "session-old-456")
        self.assertEqual(
            (self.job / "session_id").read_text(encoding="utf-8").strip(), "session-old-456"
        )

    def test_failure_keeps_session_id_and_done(self) -> None:
        os.environ["FAKE_DSH_FAIL"] = "1"
        code = runner.main(["runner.py", str(self.job)])
        self.assertEqual(code, 1)
        self.assertEqual(
            (self.job / "session_id").read_text(encoding="utf-8").strip(), "session-new-123"
        )
        self.assertTrue((self.job / "done").exists())
        self.assertIn("fake failure", (self.job / "error.log").read_text(encoding="utf-8"))

    def test_workspace_outside_jobs_dir_is_rejected(self) -> None:
        outside = self.root.parent / "outside-workspace"
        outside.mkdir(exist_ok=True)
        try:
            (self.job / "workspace").write_text(str(outside), encoding="utf-8")
            code = runner.main(["runner.py", str(self.job)])
            self.assertEqual(code, 2)
            self.assertTrue((self.job / "done").exists())
        finally:
            try:
                outside.rmdir()
            except OSError:
                pass


if __name__ == "__main__":
    unittest.main()

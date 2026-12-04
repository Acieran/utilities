"""Тесты моста Kuma → Bark: разбор события и реальная отправка на заглушку.

Запуск: python -m unittest discover -s services/bark-bridge -v
"""

from __future__ import annotations

import json
import os
import sys
import threading
import unittest
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import app  # noqa: E402


class StubBark:
    """Заглушка Bark: запоминает пуш и отвечает как настоящий сервер."""

    def __init__(self) -> None:
        self.received: list[dict] = []
        stub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:  # noqa: A003
                return

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length") or 0)
                stub.received.append(json.loads(self.rfile.read(length) or b"{}"))
                body = json.dumps({"code": 200, "message": "ok"}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/push"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class MessageTests(unittest.TestCase):
    def test_down_event(self) -> None:
        message = app.build_message({"heartbeat": {"status": 0, "name": "kwork", "msg": "timeout"}})
        self.assertIsNotNone(message)
        title, body, level = message
        self.assertIn("DOWN", title)
        self.assertIn("kwork", title)
        self.assertEqual(body, "timeout")
        self.assertEqual(level, "timeSensitive")

    def test_up_event(self) -> None:
        title, body, level = app.build_message({"heartbeat": {"status": 1, "name": "kwork"}})
        self.assertIn("UP", title)
        self.assertEqual(level, "active")

    def test_pending_and_maintenance_ignored(self) -> None:
        self.assertIsNone(app.build_message({"heartbeat": {"status": 2, "name": "x"}}))
        self.assertIsNone(app.build_message({"heartbeat": {"status": 3, "name": "x"}}))

    def test_unknown_format_still_notifies(self) -> None:
        message = app.build_message({"foo": "bar"})
        self.assertIsNotNone(message)
        self.assertIn("❔", message[0])

    def test_uses_monitor_name_fallback(self) -> None:
        title, _, _ = app.build_message({"monitor": {"name": "Bark"}, "heartbeat": {"status": 0}})
        self.assertIn("Bark", title)


class PushTests(unittest.TestCase):
    def setUp(self) -> None:
        self.stub = StubBark()
        self._saved = (app.BARK_URL, app.DEVICE_KEY, app.GROUP)
        app.BARK_URL = self.stub.url
        app.DEVICE_KEY = "test-device"
        app.GROUP = "kuma-test"

    def tearDown(self) -> None:
        app.BARK_URL, app.DEVICE_KEY, app.GROUP = self._saved
        self.stub.close()

    def test_push_payload(self) -> None:
        ok, detail = app.push("🔴 DOWN: kwork", "не отвечает", "timeSensitive")
        self.assertTrue(ok, detail)
        self.assertEqual(len(self.stub.received), 1)
        payload = self.stub.received[0]
        self.assertEqual(payload["device_key"], "test-device")
        self.assertEqual(payload["group"], "kuma-test")
        self.assertEqual(payload["level"], "timeSensitive")
        self.assertIn("DOWN", payload["title"])

    def test_push_reports_network_error(self) -> None:
        app.BARK_URL = "http://127.0.0.1:9/push"
        ok, detail = app.push("t", "b", "active")
        self.assertFalse(ok)
        self.assertTrue(detail)


class HandlerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.stub = StubBark()
        self._saved = (app.BARK_URL, app.DEVICE_KEY, app.GROUP, app.HOOK_TOKEN)
        app.BARK_URL = self.stub.url
        app.DEVICE_KEY = "test-device"
        app.GROUP = "kuma-test"
        app.HOOK_TOKEN = ""
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def tearDown(self) -> None:
        app.BARK_URL, app.DEVICE_KEY, app.GROUP, app.HOOK_TOKEN = self._saved
        self.server.shutdown()
        self.server.server_close()
        self.stub.close()

    def post(self, path: str, payload: dict, headers: dict | None = None) -> tuple[int, dict]:
        request = urllib.request.Request(
            self.base + path,
            data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json", **(headers or {})},
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                return response.status, json.loads(response.read() or b"{}")
        except urllib.error.HTTPError as exc:
            return exc.code, json.loads(exc.read() or b"{}")

    def test_healthz(self) -> None:
        with urllib.request.urlopen(self.base + "/healthz", timeout=5) as response:
            self.assertEqual(response.status, 200)

    def test_hook_sends_push(self) -> None:
        status, body = self.post("/hook", {"heartbeat": {"status": 0, "name": "kwork-agent"}})
        self.assertEqual(status, 200)
        self.assertEqual(body["status"], "sent")
        self.assertEqual(len(self.stub.received), 1)

    def test_ignored_event_returns_200(self) -> None:
        status, body = self.post("/hook", {"heartbeat": {"status": 2, "name": "x"}})
        self.assertEqual(status, 200)
        self.assertEqual(body["status"], "ignored")
        self.assertEqual(self.stub.received, [])

    def test_broken_json(self) -> None:
        request = urllib.request.Request(
            self.base + "/hook", data="{не json".encode("utf-8"), method="POST",
            headers={"Content-Type": "application/json"},
        )
        try:
            urllib.request.urlopen(request, timeout=5)
            self.fail("ожидали 400")
        except urllib.error.HTTPError as exc:
            self.assertEqual(exc.code, 400)

    def test_unknown_route(self) -> None:
        status, body = self.post("/nope", {})
        self.assertEqual(status, 404)

    def test_token_required_when_configured(self) -> None:
        app.HOOK_TOKEN = "s3cret"
        status, _ = self.post("/hook", {"heartbeat": {"status": 0, "name": "x"}})
        self.assertEqual(status, 401)
        status, body = self.post("/hook?token=s3cret", {"heartbeat": {"status": 0, "name": "x"}})
        self.assertEqual(status, 200)
        self.assertEqual(body["status"], "sent")


if __name__ == "__main__":
    unittest.main()

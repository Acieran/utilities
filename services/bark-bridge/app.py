"""Мост: webhook Uptime Kuma → пуш через Bark.

Зачем отдельный сервис: Uptime Kuma умеет webhook, но не умеет Bark. Здесь
тридцать строк логики вместо форка Kuma, плюс точка, где можно менять формат
сообщения, не трогая ни мониторинг, ни агента.

Запуск: python app.py (порт 8080). Настройки — переменные окружения.
"""

from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

BARK_URL = os.environ.get("BARK_URL", "http://bark-server:8080/push")
DEVICE_KEY = os.environ.get("BARK_DEVICE_KEY", "")
GROUP = os.environ.get("BARK_GROUP", "kuma")
PORT = int(os.environ.get("PORT", "8080"))
# Необязательный общий секрет: в Uptime Kuma укажи .../hook?token=...
HOOK_TOKEN = os.environ.get("HOOK_TOKEN", "")

STATUS_DOWN = 0
STATUS_UP = 1
SKIP_STATUSES = {2, 3}  # pending, maintenance


def push(title: str, body: str, level: str) -> tuple[bool, str]:
    payload = {
        "device_key": DEVICE_KEY,
        "title": title,
        "body": body,
        "group": GROUP,
        "level": level,
        "ttl": 3600,
    }
    request = urllib.request.Request(
        BARK_URL,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json; charset=utf-8"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            raw = response.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}: {exc.read()[:200].decode('utf-8', 'replace')}"
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return False, str(exc)
    try:
        data = json.loads(raw) if raw else {}
    except json.JSONDecodeError:
        return True, "не-JSON ответ, считаем доставленным"
    code = data.get("code")
    if code in (None, 200):
        return True, "ok"
    return False, f"bark code {code}: {data.get('message', '')}"


def build_message(payload: dict) -> tuple[str, str, str] | None:
    """Возвращает (title, body, level) или None, если событие игнорируем."""
    heartbeat = payload.get("heartbeat") or {}
    monitor = payload.get("monitor") or {}
    status = heartbeat.get("status", payload.get("status"))
    name = (
        heartbeat.get("name")
        or monitor.get("name")
        or payload.get("name")
        or "монитор"
    )
    msg = heartbeat.get("msg") or payload.get("msg") or ""

    if status in SKIP_STATUSES:
        return None
    if status == STATUS_DOWN:
        body = msg or "не отвечает"
        return f"🔴 DOWN: {name}", body[:350], "timeSensitive"
    if status == STATUS_UP:
        return f"🟢 UP: {name}", "снова в строю", "active"
    # Неизвестный формат — не молчим, но и не притворяемся, что знаем статус.
    return f"❔ {name}", (msg or json.dumps(payload, ensure_ascii=False))[:350], "active"


class Handler(BaseHTTPRequestHandler):
    server_version = "bark-bridge"

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        sys.stdout.write("%s - %s\n" % (self.address_string(), fmt % args))
        sys.stdout.flush()

    def _reply(self, code: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _token_ok(self, query: dict[str, list[str]]) -> bool:
        if not HOOK_TOKEN:
            return True
        supplied = self.headers.get("X-Token") or (query.get("token") or [""])[0]
        return supplied == HOOK_TOKEN

    def do_GET(self) -> None:  # noqa: N802
        route = urlparse(self.path).path.rstrip("/") or "/"
        if route in ("/healthz", "/"):
            self._reply(200, {"status": "ok", "bark": BARK_URL})
        else:
            self._reply(404, {"error": "не найдено"})

    def do_POST(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        if parsed.path.rstrip("/") not in ("/hook", ""):
            self._reply(404, {"error": "не найдено"})
            return
        if not self._token_ok(query):
            self._reply(401, {"error": "требуется token"})
            return
        if not DEVICE_KEY:
            self._reply(500, {"error": "BARK_DEVICE_KEY не задан"})
            return

        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            payload = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            self._reply(400, {"error": "ожидался JSON"})
            return

        message = build_message(payload)
        if message is None:
            self._reply(200, {"status": "ignored"})
            return
        title, body, level = message
        ok, detail = push(title, body, level)
        self._reply(200 if ok else 502, {"status": "sent" if ok else "failed", "detail": detail})


def main() -> int:
    if not DEVICE_KEY:
        print("! BARK_DEVICE_KEY не задан — пуши отправляться не будут", file=sys.stderr)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"bark-bridge слушает :{PORT}, Bark: {BARK_URL}, группа: {GROUP}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())

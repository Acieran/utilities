#!/usr/bin/env bash
# Идемпотентный деплой стека. Входом (Caddy, 80/443) НЕ управляет:
# сервисы публикуются на 127.0.0.1, сайты подключаются отдельно.
# Запуск: ./scripts/deploy.sh
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

command -v docker >/dev/null || die "docker не установлен — запусти scripts/bootstrap.sh"
docker compose version >/dev/null || die "нет docker compose plugin"
[[ -f .env ]] || die "нет .env: cp .env.example .env и заполни (chmod 600 .env)"

set -a
# shellcheck disable=SC1091
. ./.env
set +a

: "${DOMAIN:?DOMAIN не задан в .env}"
: "${BARK_DEVICE_KEY:?BARK_DEVICE_KEY не задан в .env}"
AGENT_PORT="${AGENT_PORT:-18099}"

say "предварительная проверка конфигурации"
if ! docker compose config -q 2>/tmp/compose-check.txt; then
    cat /tmp/compose-check.txt >&2
    die "docker compose config не прошёл"
fi
echo "  compose config: OK"

say "код приложения"
if [[ -d services/kwork-agent/.git ]]; then
    git -C services/kwork-agent pull --ff-only
else
    : "${KWORK_AGENT_REPO:?KWORK_AGENT_REPO не задан — нечего клонировать}"
    git clone "${KWORK_AGENT_REPO}" services/kwork-agent
fi

say "сборка образа kwork-agent"
docker compose build kwork-agent

say "права на том данных (UID 10001 внутри контейнера)"
docker compose run --rm --no-deps --user root --entrypoint sh kwork-agent \
    -c 'chown -R 10001:10001 /app/data' >/dev/null

say "сторонние образы"
docker compose pull --ignore-buildable 2>/dev/null || true

say "запуск"
# --remove-orphans намеренно не используем: он снесёт watchtower,
# когда профиль updates не активен.
docker compose up -d --build

say "ожидание health"
for _ in $(seq 1 45); do
    status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' kwork-agent 2>/dev/null || echo missing)
    [[ "${status}" == "healthy" ]] && break
    sleep 2
done
if [[ "${status}" != "healthy" ]]; then
    echo "! kwork-agent не стал healthy (${status}); последние строки лога:" >&2
    docker compose logs --tail=50 kwork-agent >&2 || true
    exit 1
fi
echo "  kwork-agent: healthy"

say "проверка loopback-портов"
check_url() {
    local url="$1" name="$2"
    if curl -fsS -m 5 -o /dev/null "${url}" 2>/dev/null; then
        echo "  ${name}: отвечает"
    else
        echo "  ! ${name}: не отвечает (${url})"
    fi
}
check_url "http://127.0.0.1:${AGENT_PORT}/api/health" "kwork-agent ${AGENT_PORT}"
check_url "http://127.0.0.1:${BARK_PORT:-18081}/healthz" "bark-server ${BARK_PORT:-18081}"

say "состояние"
docker compose ps

cat <<EOF

Стек поднят. Он НЕ трогает Caddy и 80/443: всё живёт на 127.0.0.1.

Следующий шаг — подключить сайты к существующему Caddy:
  ./scripts/caddy-config.sh              # сгенерировать и показать инструкции
  ./scripts/caddy-config.sh --install    # установить и перезагрузить Caddy

Адреса (после настройки Caddy и DNS):
  https://kwork.${DOMAIN}   дашборд агента
  https://kuma.${DOMAIN}    мониторинг
  https://logs.${DOMAIN}    логи
  https://bark.${DOMAIN}    свой Bark
  https://${DOMAIN}         лендинг

Проверка без Caddy:  curl -fsS http://127.0.0.1:${AGENT_PORT}/api/health
Логи:                docker compose logs -f --tail=50 kwork-agent
Бэкап:               ./scripts/backup.sh
EOF

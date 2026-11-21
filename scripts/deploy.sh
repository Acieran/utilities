#!/usr/bin/env bash
# Идемпотентный деплой: подтянуть код, собрать, поднять, дождаться health.
# Запуск: ./scripts/deploy.sh [-y]   (-y — без подтверждения)
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

command -v docker >/dev/null || die "docker не установлен — сначала scripts/bootstrap.sh"
docker compose version >/dev/null || die "нет docker compose plugin"
[[ -f .env ]] || die "нет .env: cp .env.example .env и заполни (chmod 600 .env)"

set -a
# shellcheck disable=SC1091
. ./.env
set +a

: "${DOMAIN:?DOMAIN не задан в .env}"
: "${BARK_DEVICE_KEY:?BARK_DEVICE_KEY не задан в .env}"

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
    if [[ "${status}" == "healthy" ]]; then
        echo "kwork-agent: healthy"
        break
    fi
    sleep 2
done
status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' kwork-agent 2>/dev/null || echo missing)
if [[ "${status}" != "healthy" ]]; then
    echo "! kwork-agent не стал healthy (${status}); последние строки лога:" >&2
    docker compose logs --tail=50 kwork-agent >&2 || true
    exit 1
fi

say "состояние"
docker compose ps

cat <<EOF

Готово. Адреса:
  https://kwork.${DOMAIN}   дашборд агента
  https://kuma.${DOMAIN}    мониторинг
  https://logs.${DOMAIN}    логи
  https://bark.${DOMAIN}    свой Bark
  https://${DOMAIN}         лендинг

Проверка изнутри:  docker compose exec -T kwork-agent python -m kwork_agent status
Логи:              docker compose logs -f --tail=50 kwork-agent
Бэкап:             ./scripts/backup.sh
EOF

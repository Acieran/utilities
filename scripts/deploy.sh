#!/usr/bin/env bash
# Поднять/обновить ВСЕ стеки разом. Каждый стек при этом остаётся отдельным
# compose-проектом: упасть, обновиться или остановиться он может сам.
# Запуск: ./scripts/deploy.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}"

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
BIND_HOST="${BIND_HOST:-127.0.0.1}"

say "общая сеть"
./scripts/network.sh

# Порядок важен: bark нужен мосту мониторинга; остальные независимы.
say "стеки"
for stack in bark kwork-agent monitoring logs landing; do
    echo "--- ${stack}"
    ./scripts/stack.sh "${stack}" update
done

say "ожидание health kwork-agent"
for _ in $(seq 1 45); do
    status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' kwork-agent 2>/dev/null || echo missing)
    [[ "${status}" == "healthy" ]] && break
    sleep 2
done
if [[ "${status}" != "healthy" ]]; then
    echo "! kwork-agent не стал healthy (${status}); последние строки лога:" >&2
    docker logs --tail=50 kwork-agent >&2 || true
    exit 1
fi
echo "  healthy"

say "проверка доступности"
check_url() {
    local url="$1" name="$2"
    if curl -fsS -m 5 -o /dev/null "${url}" 2>/dev/null; then
        echo "  ${name}: отвечает"
    else
        echo "  ! ${name}: не отвечает (${url})"
    fi
}
check_url "http://${BIND_HOST}:${AGENT_PORT}/api/health" "kwork-agent"
check_url "http://${BIND_HOST}:${BARK_PORT:-18081}/healthz" "bark-server"

say "текущее состояние"
./scripts/status.sh

cat <<EOF

Стеки подняты. Вход по-прежнему не наш: всё слушает ${BIND_HOST}.

Если Caddy ещё не настроен:
  ./scripts/caddy-config.sh              # сгенерировать фрагмент
  ./scripts/caddy-config.sh --install    # записать в существующий Caddy

Дальше по компонентам:
  ./scripts/stack.sh <stack> update|down|logs|ps
  ./scripts/status.sh --ports            # что живо прямо сейчас
EOF

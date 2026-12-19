#!/usr/bin/env bash
# Поднять/обновить ВСЕ стеки разом. Каждый стек при этом остаётся отдельным
# compose-проектом: упасть, обновиться или остановиться он может сам.
# Запуск: bash "${ROOT}/scripts/deploy.sh"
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
bash "${ROOT}/scripts/network.sh"

# Код приложения лежит внутри стека (stacks/kwork-agent/app). Так контекст сборки
# не выходит за каталог compose-проекта — иначе buildx требует fs.read-привилегии.
APP_DIR="${ROOT}/stacks/kwork-agent/app"
say "код приложения"
if [[ -f "${APP_DIR}/Dockerfile" ]]; then
    echo "  уже на месте: ${APP_DIR}"
elif [[ -n "${KWORK_AGENT_REPO:-}" ]]; then
    echo "  клонирую ${KWORK_AGENT_REPO}"
    rm -rf "${APP_DIR}"
    git clone --depth 1 "${KWORK_AGENT_REPO}" "${APP_DIR}"
elif [[ -n "${KWORK_AGENT_SRC:-}" && -d "${KWORK_AGENT_SRC}" ]]; then
    echo "  копирую из ${KWORK_AGENT_SRC}"
    mkdir -p "${APP_DIR}"
    rsync -a --delete \
        --exclude data --exclude reports --exclude .git --exclude .recon \
        "${KWORK_AGENT_SRC%/}/" "${APP_DIR}/"
else
    die "нет кода приложения в ${APP_DIR}.
    Варианты:
      1) в .env: KWORK_AGENT_REPO=<git-URL> — deploy.sh склонирует;
      2) скопировать с машины, где код есть:
         rsync -a --exclude data --exclude .git ~/kwork-agent/ root@<host>:${APP_DIR}/"
fi
[[ -f "${APP_DIR}/Dockerfile" ]] || die "в ${APP_DIR} нет Dockerfile — проверь источник кода"

# Порядок важен: bark нужен мосту мониторинга; остальные независимы.
say "стеки"
for stack in bark kwork-agent monitoring landing; do
    echo "--- ${stack}"
    bash "${ROOT}/scripts/stack.sh" "${stack}" update
done

DOZZLE_AUTH_MODE="${DOZZLE_AUTH_MODE:-forward}"
if [[ "${DOZZLE_AUTH_MODE}" == "simple" && ! -f "${ROOT}/generated/dozzle-users.yml" ]]; then
    echo "--- logs: пропущено, режим simple без generated/dozzle-users.yml"
    echo "    включить: ./scripts/dozzle-auth.sh"
else
    echo "--- logs"
    bash "${ROOT}/scripts/stack.sh" logs update
fi

if [[ -n "${WORKER_GH_TOKEN:-}" ]]; then
    echo "--- worker"
    bash "${ROOT}/scripts/stack.sh" worker update
else
    echo "--- worker: пропущено (нет WORKER_GH_TOKEN в .env)"
fi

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

say "вход (Caddy)"
CADDY_RESOLVED=$(bash "${ROOT}/scripts/caddy-config.sh" --print-mode)
case "${CADDY_RESOLVED}" in
    docker)
        echo "  Caddy на сервере не найден — поднимаю свой стек caddy (CADDY_MODE=auto)"
        bash "${ROOT}/scripts/caddy-config.sh" --mode docker --install --yes
        ;;
    external)
        echo "  Caddy уже есть на сервере — стек его не трогает"
        echo "  подключить сайты: ./scripts/caddy-config.sh --install"
        ;;
    *)
        echo "  ! не смог определить режим Caddy: ${CADDY_RESOLVED}"
        ;;
esac

say "текущее состояние"
bash "${ROOT}/scripts/status.sh"

cat <<EOF

Стеки подняты. Вход по-прежнему не наш: всё слушает ${BIND_HOST}.

Вход:
  свой Caddy (если его не было) уже поднят стеком caddy;
  существующий Caddy — подключи фрагмент: ./scripts/caddy-config.sh --install

Дальше по компонентам:
  ./scripts/stack.sh <stack> update|down|logs|ps
  bash "${ROOT}/scripts/status.sh" --ports            # что живо прямо сейчас
EOF

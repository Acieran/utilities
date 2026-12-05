#!/usr/bin/env bash
# Управление одним стеком. Каждый компонент — отдельный compose-проект
# в stacks/<name>/, поэтому их можно поднимать, ронять и обновлять по отдельности.
#
# Использование:
#   ./scripts/stack.sh <stack> up|update|down|restart|pull|ps|logs|exec [аргументы]
# Примеры:
#   ./scripts/stack.sh kwork-agent update
#   ./scripts/stack.sh bark logs
#   ./scripts/stack.sh kwork-agent exec python -m kwork_agent status
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STACK="${1:-}"
ACTION="${2:-up}"
shift $(( $# > 2 ? 2 : $# )) || true

die() { printf '! %s\n' "$1" >&2; exit 1; }

[[ -n "${STACK}" ]] || die "использование: $0 <stack> <up|update|down|restart|pull|ps|logs|exec> [аргументы]"
DIR="${ROOT}/stacks/${STACK}"
[[ -f "${DIR}/compose.yaml" ]] || {
    echo "Доступные стеки: $(cd "${ROOT}/stacks" && ls -1 | tr '\n' ' ')" >&2
    die "нет стека ${STACK}"
}
[[ -f "${ROOT}/.env" ]] || die "нет .env: cp .env.example .env и заполни"
set -a
# shellcheck disable=SC1091
. "${ROOT}/.env"
set +a

COMPOSE=(docker compose
    --project-name "utilities-${STACK}"
    --env-file "${ROOT}/.env"
    -f "${DIR}/compose.yaml")

if [[ "${STACK}" == "logs" && "${DOZZLE_AUTH_MODE:-forward}" == "simple" \
      && ! -f "${ROOT}/generated/dozzle-users.yml" ]]; then
    if [[ "${ACTION}" == "up" || "${ACTION}" == "update" ]]; then
        die "нет generated/dozzle-users.yml — сначала ./scripts/dozzle-auth.sh
    (иначе docker создаст каталог на месте файла и Dozzle не запустится)"
    fi
fi

# Все стеки живут в общей сети; создаём её при первом обращении.
if ! docker network inspect "${UTILITIES_NETWORK:-utilities-net}" >/dev/null 2>&1; then
    bash "${ROOT}/scripts/network.sh" >/dev/null
fi

HAS_BUILD=0
grep -q '^    build:' "${DIR}/compose.yaml" && HAS_BUILD=1

cd "${DIR}"
case "${ACTION}" in
    up)
        if [[ "${HAS_BUILD}" == "1" ]]; then
            "${COMPOSE[@]}" up -d --build
        else
            "${COMPOSE[@]}" up -d
        fi
        ;;
    update)
        if [[ "${HAS_BUILD}" == "1" ]]; then
            "${COMPOSE[@]}" build
        fi
        "${COMPOSE[@]}" pull --ignore-buildable 2>/dev/null || true
        "${COMPOSE[@]}" up -d
        ;;
    down)    "${COMPOSE[@]}" down ;;
    restart) "${COMPOSE[@]}" restart ;;
    pull)    "${COMPOSE[@]}" pull ;;
    ps)      "${COMPOSE[@]}" ps ;;
    logs)    "${COMPOSE[@]}" logs --tail=100 -f "$@" ;;
    exec)    "${COMPOSE[@]}" exec -T "$@" ;;
    *)       die "неизвестное действие «${ACTION}»" ;;
esac

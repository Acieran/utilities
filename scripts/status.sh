#!/usr/bin/env bash
# Что сейчас развёрнуто: стеки, контейнеры, состояние, здоровье, порты, тома.
# Только чтение. Запуск: ./scripts/status.sh [--ports]
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT}" || exit 1

CHECK_PORTS=0
[[ "${1:-}" == "--ports" ]] && CHECK_PORTS=1

hr() { printf '\n===== %s =====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

have docker || { echo "docker не установлен"; exit 1; }

hr "сеть"
if docker network inspect utilities-net >/dev/null 2>&1; then
    docker network inspect utilities-net \
        --format 'utilities-net: есть, контейнеров {{len .Containers}}'
else
    echo "utilities-net: НЕТ (создать: ./scripts/network.sh)"
fi

hr "стеки (проекты compose)"
# shellcheck disable=SC2016
docker compose ls -a 2>/dev/null | awk 'NR==1 || /utilities-/' \
    || echo "  нет запущенных проектов"

hr "контейнеры"
docker ps -a \
    --filter "label=com.docker.compose.project" \
    --format '{{.Label "com.docker.compose.project"}}|{{.Names}}|{{.State}}|{{.Status}}' \
    | awk -F'|' 'NF==4 {
        proj=$1; sub(/^utilities-/, "", proj);
        printf "  %-14s %-20s %-10s %s\n", proj, $2, $3, $4
    }'

hr "healthcheck-и"
for c in $(docker ps --format '{{.Names}}' 2>/dev/null); do
    h=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}—{{end}}' "$c" 2>/dev/null)
    [[ "$h" == "—" ]] && continue
    printf "  %-20s %s\n" "$c" "$h"
done

hr "тома"
docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E '^(kwork-data|bark-data|kuma-data)$' \
    | while read -r v; do
        size=$(docker run --rm -v "${v}:/v:ro" alpine:3.20 du -sh /v 2>/dev/null | cut -f1)
        printf "  %-14s %s\n" "$v" "${size:-?}"
    done
[[ -z "$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E '^(kwork-data|bark-data|kuma-data)$')" ]] && echo "  (нет наших томов)"

hr "порты стека"
env_get() { [ -f .env ] && grep -E "^$1=" .env 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"'"'"; }
BIND_HOST=$(env_get BIND_HOST); BIND_HOST=${BIND_HOST:-127.0.0.1}
AGENT_PORT=$(env_get AGENT_PORT); AGENT_PORT=${AGENT_PORT:-18099}
KUMA_PORT=$(env_get KUMA_PORT); KUMA_PORT=${KUMA_PORT:-13001}
DOZZLE_PORT=$(env_get DOZZLE_PORT); DOZZLE_PORT=${DOZZLE_PORT:-18080}
BARK_PORT=$(env_get BARK_PORT); BARK_PORT=${BARK_PORT:-18081}
LANDING_PORT=$(env_get LANDING_PORT); LANDING_PORT=${LANDING_PORT:-18082}

printf "  привязка: %s\n" "${BIND_HOST}"
if [[ "${CHECK_PORTS}" == "1" ]]; then
    check() {
        local port="$1" name="$2" path="$3"
        if curl -fsS -m 3 -o /dev/null "http://${BIND_HOST}:${port}${path}" 2>/dev/null; then
            printf "  %-22s %s:%s  отвечает\n" "${name}" "${BIND_HOST}" "${port}"
        else
            printf "  %-22s %s:%s  НЕ отвечает\n" "${name}" "${BIND_HOST}" "${port}"
        fi
    }
    check kwork-agent "${AGENT_PORT}" "/api/health"
    check uptime-kuma "${KUMA_PORT}" "/"
    check dozzle "${DOZZLE_PORT}" "/"
    check bark-server "${BARK_PORT}" "/healthz"
    check landing "${LANDING_PORT}" "/"
else
    printf "  %-22s %s\n" "kwork-agent" "${AGENT_PORT}"
    printf "  %-22s %s\n" "uptime-kuma" "${KUMA_PORT}"
    printf "  %-22s %s\n" "dozzle" "${DOZZLE_PORT}"
    printf "  %-22s %s\n" "bark-server" "${BARK_PORT}"
    printf "  %-22s %s\n" "landing" "${LANDING_PORT}"
    echo "  (проверить доступность: ./scripts/status.sh --ports)"
fi

hr "образы и место"
docker system df 2>/dev/null | sed -n '1,5p'

hr "что дальше"
echo "  отдельный стек:  ./scripts/stack.sh <name> up|update|down|logs|ps"
echo "  все сразу:       ./scripts/deploy.sh"

#!/usr/bin/env bash
# Общая сеть для независимых стеков. Каждый стек подключается к ней как external,
# поэтому kwork-agent видит bark-server, а Kuma — любого из них.
# Идемпотентно: повторный запуск ничего не меняет.
set -euo pipefail

NET="${UTILITIES_NETWORK:-utilities-net}"

if ! docker info >/dev/null 2>&1; then
    echo "! нет доступа к docker-демону (пользователь не в группе docker или демон не запущен)" >&2
    exit 1
fi

if docker network inspect "${NET}" >/dev/null 2>&1; then
    echo "сеть ${NET} уже есть"
else
    docker network create "${NET}" >/dev/null
    echo "сеть ${NET} создана"
fi

docker network inspect "${NET}" \
    --format 'контейнеров в сети: {{len .Containers}}' 2>/dev/null || true

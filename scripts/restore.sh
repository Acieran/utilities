#!/usr/bin/env bash
# Восстановление базы из архива.
# Запуск: ./scripts/restore.sh /path/to/kwork-agent-backup-*.tar.gz
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }

ARCHIVE="${1:-}"
[[ -n "${ARCHIVE}" ]] || { echo "использование: $0 <архив.tar.gz>" >&2; exit 1; }
[[ -f "${ARCHIVE}" ]] || { echo "! файл не найден: ${ARCHIVE}" >&2; exit 1; }

mkdir -p backups
BASE="$(basename "${ARCHIVE}")"
if [[ "$(cd "$(dirname "${ARCHIVE}")" && pwd)" != "$(pwd)/backups" ]]; then
    cp "${ARCHIVE}" "backups/${BASE}"
fi

# Образ должен быть собран (стек kwork-agent хотя бы раз поднимался).
docker image inspect kwork-agent:local >/dev/null 2>&1 || {
    echo "! нет образа kwork-agent:local — сначала ./scripts/stack.sh kwork-agent update" >&2
    exit 1
}

say "остановка агента"
docker stop kwork-agent >/dev/null 2>&1 || true

say "восстановление в том kwork-data"
# Отдельный контейнер, именованный том и права обратно на UID 10001.
docker run --rm --user root \
    -v kwork-data:/data \
    -v "${PWD}/backups:/backup:ro" \
    --entrypoint sh kwork-agent:local -c \
    "python -m kwork_agent restore --from '/backup/${BASE}' --force --to /data/kwork.db \
     && chown -R 10001:10001 /data"

say "запуск"
docker start kwork-agent >/dev/null
sleep 5

say "проверка"
docker exec -T kwork-agent python -m kwork_agent status | head -12

echo
echo "Сверь число заказов с манифестом бэкапа:"
echo "  docker run --rm -v kwork-data:/data alpine:3.20 sh -c 'tar xzOf /data/backups/${BASE} manifest.json'"

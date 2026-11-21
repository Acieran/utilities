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

say "остановка агента"
docker compose stop kwork-agent

say "восстановление"
docker compose run --rm --no-deps --user root \
    -v "${PWD}/backups:/backup:ro" \
    --entrypoint sh kwork-agent -c \
    "python -m kwork_agent restore --from '/backup/${BASE}' --force && chown -R 10001:10001 /app/data"

say "запуск"
docker compose start kwork-agent
sleep 5

say "проверка"
docker compose exec -T kwork-agent python -m kwork_agent status | head -12

echo
echo "Сверь число заказов с манифестом бэкапа:"
echo "  docker compose exec -T kwork-agent sh -c 'tar xzOf /app/data/backups/${BASE} manifest.json'"

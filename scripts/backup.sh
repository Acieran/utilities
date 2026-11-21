#!/usr/bin/env bash
# Бэкап данных: консистентный снапшот базы внутри контейнера + копия на хост.
# Опционально — отправка в restic, если в .env заданы RESTIC_REPOSITORY/RESTIC_PASSWORD.
# Запуск: ./scripts/backup.sh
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }

[[ -f .env ]] && { set -a; . ./.env; set +a; }
mkdir -p backups

say "снапшот базы (VACUUM INTO, без остановки агента)"
docker compose exec -T kwork-agent python -m kwork_agent backup --out /app/data/backups

say "копия на хост"
latest=$(docker compose exec -T kwork-agent sh -c 'ls -1t /app/data/backups/*.tar.gz 2>/dev/null | head -1' | tr -d '\r')
[[ -n "${latest}" ]] || { echo "! архив не найден внутри контейнера" >&2; exit 1; }
docker cp "kwork-agent:${latest}" backups/
host_file="backups/$(basename "${latest}")"

say "проверка архива"
docker compose exec -T kwork-agent python -m kwork_agent backup --check "${latest}"

say "ротация локальных копий (оставляем 14)"
# shellcheck disable=SC2012
ls -1t backups/*.tar.gz 2>/dev/null | tail -n +15 | xargs -r rm -f

if [[ -n "${RESTIC_REPOSITORY:-}" ]]; then
    say "restic -> ${RESTIC_REPOSITORY}"
    docker run --rm \
        -e RESTIC_REPOSITORY -e RESTIC_PASSWORD \
        -v "${PWD}/backups:/backups:ro" \
        restic/restic backup --tag kwork /backups
    docker run --rm -e RESTIC_REPOSITORY -e RESTIC_PASSWORD \
        restic/restic forget --keep-daily 7 --keep-weekly 4 --prune
else
    echo
    echo "restic не настроен (RESTIC_REPOSITORY пуст) — бэкап лежит только локально:"
fi
ls -lh "${host_file}"

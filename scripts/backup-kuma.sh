#!/usr/bin/env bash
# Бэкап тома Uptime Kuma. Для миграции v1 → v2 обязателен.
#
#   ./scripts/backup-kuma.sh                # стоп -> архив -> старт (обычный бэкап)
#   ./scripts/backup-kuma.sh --keep-stopped # стоп -> архив, дальше обновляешь сам
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

KEEP_STOPPED=0
[[ "${1:-}" == "--keep-stopped" ]] && KEEP_STOPPED=1

command -v docker >/dev/null || die "нужен docker"
docker volume inspect kuma-data >/dev/null 2>&1 || die "том kuma-data не найден: Kuma ещё не запускалась"

mkdir -p backups
STAMP=$(date +%Y%m%d-%H%M%S)
ARCHIVE="/backup/kuma-data-${STAMP}.tgz"

say "останавливаю monitoring"
bash scripts/stack.sh monitoring down >/dev/null

say "архивирую том kuma-data"
docker run --rm \
    -v kuma-data:/data:ro \
    -v "${PWD}/backups:/backup" \
    alpine:3.20 sh -c "tar czf '${ARCHIVE}' -C /data ."

HOST_ARCHIVE="backups/kuma-data-${STAMP}.tgz"
[[ -s "${HOST_ARCHIVE}" ]] || die "архив не создан"
chmod 600 "${HOST_ARCHIVE}"
say "готово"
ls -lh "${HOST_ARCHIVE}"

if [[ "${KEEP_STOPPED}" == "1" ]]; then
    cat <<EOF

Стек monitoring остановлен. Дальше:
  ./scripts/stack.sh monitoring update    # поднимет Kuma v2 и запустит миграцию
  docker logs -f uptime-kuma              # следи за миграцией, НЕ прерывай

Откат, если миграция сломалась:
  docker run --rm -v kuma-data:/data -v "\$PWD/backups:/backup" alpine:3.20 \\
    sh -c 'rm -rf /data/* && tar xzf /backup/$(basename "${HOST_ARCHIVE}") -C /data'
  # затем верни image: louislam/uptime-kuma:1 в stacks/monitoring/compose.yaml
  ./scripts/stack.sh monitoring update
EOF
else
    say "поднимаю monitoring обратно"
    bash scripts/stack.sh monitoring up >/dev/null
    echo "  ок"
fi

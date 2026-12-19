#!/usr/bin/env bash
# Проверка сетевой доступности всего, что нужно стеку, С ЭТОГО сервера.
# Запускать сразу после выдачи VPS: от результата зависит выбор локации.
# Только чтение: ничего не устанавливает и не меняет.
set -uo pipefail

say() { printf '\n==> %s\n' "$1"; }
GOOD=0
BAD=0

# check <имя> <url> <ожидаемые коды через |>
check() {
    local name="$1" url="$2" expect="$3" code time
    read -r code time < <(curl -sS -o /dev/null -m 12 \
        -w '%{http_code} %{time_total}' "$url" 2>/dev/null || echo "000 0")
    if [[ "|${expect}|" == *"|${code}|"* ]]; then
        printf '  ✅ %-24s %s  %ss\n' "${name}" "${code}" "${time}"
        GOOD=$((GOOD + 1))
    else
        printf '  ❌ %-24s %s (ждали %s)  %ss\n' "${name}" "${code}" "${expect}" "${time}"
        BAD=$((BAD + 1))
    fi
}

say "геолокация сервера"
curl -sS -m 8 https://ipinfo.io/json 2>/dev/null \
    | tr ',' '\n' | grep -E '"(ip|city|region|country|org)"' | tr -d '"' || echo "  ipinfo недоступен"

say "то, без чего стек не работает"
check "Kwork (сканирование)" "https://kwork.ru/projects" "200"
check "Docker Hub" "https://registry-1.docker.io/v2/" "200|401"
check "GHCR (образы)" "https://ghcr.io" "200|301|302"
check "apt Docker" "https://download.docker.com/linux/ubuntu/" "200|301"

say "уведомления"
check "свой Bark (позже)" "https://api.day.app/" "200"
check "APNs (iOS-пуши)" "https://api.push.apple.com/" "405|403|200"

say "воркер задач (GitHub Issues)"
check "GitHub API" "https://api.github.com/" "200"
check "npm registry (сборка DSH)" "https://registry.npmjs.org/" "200"

say "опционально"
check "DeepSeek API" "https://api.deepseek.com/" "200|401"
check "Telegram (не требуется)" "https://api.telegram.org/" "200|302"

say "итог"
printf '  доступно: %s, проблем: %s\n' "${GOOD}" "${BAD}"
if [[ "${BAD}" -gt 0 ]]; then
    cat <<'EOF'

  Если Kwork отдаёт 403/302 — с этой локации площадка не пускает:
    • другой провайдер/локация (тест занимает минуту, стоит до оплаты месяца);
    • прокси/резидентный IP для скана;
    • оставить скан на домашней машине, а на сервере только уведомления.

  Если недоступен Docker Hub — сборка/запуск сторонних образов не пройдёт:
    • зеркало реестра (см. docs/BACKLOG.md, PF-2);
    • или провайдер с доступом к registry-1.docker.io.

  Telegram не нужен: уведомления идут через свой Bark.
EOF
fi
exit 0

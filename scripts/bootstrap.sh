#!/usr/bin/env bash
# Подготовка НЕПУСТОГО хоста: только то, чего может не хватать.
# Ничего чужого не ломает: не трогает Caddy, firewall, swap, часовой пояс,
# SSH и уже запущенные контейнеры — только проверяет и сообщает.
#
# Запуск: bash scripts/bootstrap.sh   (sudo нужен только для установки Docker)
set -euo pipefail

say() { printf '\n==> %s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
warn() { printf '  ! %s\n' "$1"; }

say "система"
. /etc/os-release 2>/dev/null || true
echo "  ${PRETTY_NAME:-неизвестно}, $(uname -r)"
echo "  пользователь: $(id -un)"

say "базовые утилиты"
MISSING=()
for tool in curl git jq rsync; do
    have "${tool}" || MISSING+=("${tool}")
done
dpkg -s ca-certificates >/dev/null 2>&1 || MISSING+=("ca-certificates")
if ((${#MISSING[@]})); then
    echo "  не хватает: ${MISSING[*]} — ставлю"
    SUDO=""
    have sudo && [[ ${EUID} -ne 0 ]] && SUDO="sudo"
    ${SUDO} apt-get update -qq
    ${SUDO} apt-get install -y -qq "${MISSING[@]}"
else
    echo "  всё на месте"
fi

say "Docker"
if have docker; then
    docker --version
    if docker compose version >/dev/null 2>&1; then
        docker compose version
    else
        warn "нет compose plugin — установи пакет docker-compose-plugin"
    fi
    if ! docker ps >/dev/null 2>&1; then
        warn "демон недоступен текущему пользователю: добавь себя в группу docker и перелогинься"
    fi
else
    echo "  не установлен — ставлю из официального репозитория"
    SUDO=""
    have sudo && [[ ${EUID} -ne 0 ]] && SUDO="sudo"
    ${SUDO} install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | ${SUDO} tee /etc/apt/keyrings/docker.asc >/dev/null
    ${SUDO} chmod a+r /etc/apt/keyrings/docker.asc
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
        | ${SUDO} tee /etc/apt/sources.list.d/docker.list >/dev/null
    ${SUDO} apt-get update -qq
    ${SUDO} apt-get install -y -qq docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin
    ${SUDO} systemctl enable --now docker
    if [[ ${EUID} -ne 0 ]]; then
        ${SUDO} usermod -aG docker "$(id -un)" || true
        warn "добавил в группу docker — нужен новый вход в сессию"
    fi
fi

say "что уже занято (ничего не меняем)"
if have systemctl && systemctl is-active --quiet caddy 2>/dev/null; then
    echo "  Caddy: systemd, активен — стек его не трогает"
elif have docker && docker ps --format '{{.Image}}' 2>/dev/null | grep -qi caddy; then
    echo "  Caddy: контейнер — стек его не трогает"
else
    warn "Caddy не найден: стек поднимется, но сайты не будут доступны снаружи"
fi
if have ufw; then
    echo "  ufw: $(ufw status 2>/dev/null | head -1 || echo 'нет доступа без sudo')"
fi

say "ресурсы (для справки)"
have free && free -h | sed -n '2p'
have df && df -h / | tail -1
TOTAL_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
[[ "${TOTAL_MB}" -lt 1500 ]] && warn "меньше 1.5 ГБ RAM: мониторингу может не хватить"
SWAP_MB=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo)
[[ "${SWAP_MB}" -eq 0 ]] && warn "swap не настроен (для 2 ГБ терпимо, для 1 ГБ — нет)"

say "готово"
cat <<EOF
Дальше:
  1) ./scripts/preflight.sh               — что занято и какой Caddy (только чтение)
  2) cp .env.example .env && chmod 600 .env && \$EDITOR .env
  3) ./scripts/deploy.sh                 — стек на 127.0.0.1
  4) ./scripts/caddy-config.sh           — сайты в существующий Caddy
EOF

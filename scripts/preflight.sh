#!/usr/bin/env bash
# scripts/preflight.sh — read-only проверка сервера перед bootstrap.sh
# Ничего не меняет: можно запускать на рабочем хосте.
# Всё нужное для решения «как встроиться в существующий Caddy» — в конце.
set -uo pipefail

hr() { printf '\n===== %s =====\n' "$1"; }
cmd() { command -v "$1" >/dev/null 2>&1; }

hr "OS / kernel / host"
. /etc/os-release
echo "distro: ${PRETTY_NAME}"
echo "kernel: $(uname -r)"
echo "host:   $(hostname -f 2>/dev/null || hostname)"
echo "uptime: $(uptime -p 2>/dev/null)"

hr "время / TZ"
timedatectl 2>/dev/null | sed -n '1,6p'

hr "ресурсы"
free -h
df -h /
echo "swap:"; swapon --show || echo "  (нет swap)"
echo "zram:"; lsblk 2>/dev/null | grep -i zram || echo "  (нет zram)"

hr "пользователи и sudo"
id deploy 2>/dev/null || echo "  deploy: нет"
id -nG deploy 2>/dev/null
for f in /etc/sudoers.d/*; do
  [ -f "$f" ] && { echo "### $f"; cat "$f"; }
done

hr "SSH"
sshd -T 2>/dev/null | grep -Ei '^(port|passwordauthentication|permitrootlogin|pubkeyauthentication|allowusers|allowgroups)' \
  || echo "  sshd -T недоступен"
echo "--- listen"
ss -tlnp 2>/dev/null | grep -E 'sshd|:22\b|:2222' || true
echo "--- authorized_keys"
for h in /root /home/*; do
  [ -f "$h/.ssh/authorized_keys" ] && \
    echo "$h/.ssh/authorized_keys: $(wc -l <"$h/.ssh/authorized_keys") ключ(ей)"
done

hr "пакеты, которые ставит bootstrap"
for p in ca-certificates curl gnupg git ufw fail2ban jq unattended-upgrades \
         docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
  dpkg -s "$p" >/dev/null 2>&1 \
    && echo "  [x] $p $(dpkg-query -W -f='${Version}' "$p")" \
    || echo "  [ ] $p"
done

hr "Docker"
if cmd docker; then
  docker --version
  systemctl is-active docker
  docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}' 2>/dev/null | head
  echo "--- compose projects"
  docker compose ls 2>/dev/null || docker-compose ls 2>/dev/null || true
else
  echo "  docker не установлен"
fi

hr "UFW"
cmd ufw && ufw status verbose || echo "  ufw не установлен"

hr "fail2ban"
cmd fail2ban-client && { systemctl is-active fail2ban; fail2ban-client status 2>/dev/null; } || true

hr "занятые TCP-порты"
ss -tlnp 2>/dev/null | awk 'NR==1 || /LISTEN/'

hr "apt: автообновления"
cat /etc/apt/apt.conf.d/20auto-upgrades 2>/dev/null || echo "  (нет 20auto-upgrades)"

# ---------------------------------------------------------------------------
# Ниже — то, что важно именно для установки стека на НЕПУСТОЙ хост.
# ---------------------------------------------------------------------------
hr "Caddy (вход уже может быть занят — стек его не трогает)"
CADDY_MODE="none"
CADDY_CONTAINER=""
if cmd systemctl && systemctl is-active --quiet caddy 2>/dev/null; then
  CADDY_MODE="systemd"
  echo "режим: systemd"
  cmd caddy && echo "версия: $(caddy version 2>/dev/null | head -1)"
  echo "конфиг: /etc/caddy/Caddyfile $([ -f /etc/caddy/Caddyfile ] && echo "($(wc -l </etc/caddy/Caddyfile) строк)")"
  echo "conf.d: $([ -d /etc/caddy/conf.d ] && ls -1 /etc/caddy/conf.d | tr '\n' ' ' || echo 'нет')"
  echo "уже импортируется: $(grep -c '^import' /etc/caddy/Caddyfile 2>/dev/null || echo 0) строк import"
  echo "домены в конфиге:"; grep -oE '^[a-z0-9.-]+\.[a-z]{2,}' /etc/caddy/Caddyfile 2>/dev/null | sed 's/^/  /' | head -20
elif cmd docker; then
  CADDY_CONTAINER=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | awk 'tolower($2) ~ /caddy/ {print $1; exit}')
  if [ -n "${CADDY_CONTAINER}" ]; then
    CADDY_MODE="docker"
    echo "режим: docker, контейнер ${CADDY_CONTAINER}"
    docker inspect "${CADDY_CONTAINER}" --format '  image: {{.Config.Image}}
  network: {{.HostConfig.NetworkMode}}
  mounts: {{range .Mounts}}{{.Source}}=>{{.Destination}} {{end}}' 2>/dev/null
    docker exec "${CADDY_CONTAINER}" caddy version 2>/dev/null | sed 's/^/  версия: /'
  fi
fi
[ "${CADDY_MODE}" = "none" ] && echo "Caddy не найден (ни systemd, ни docker)"

hr "порты стека utilities (только 127.0.0.1)"
# Читаем .env без его исполнения.
env_get() { [ -f .env ] && grep -E "^$1=" .env 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '"' | tr -d "'"; }
AGENT_PORT=$(env_get AGENT_PORT); AGENT_PORT=${AGENT_PORT:-18099}
KUMA_PORT=$(env_get KUMA_PORT); KUMA_PORT=${KUMA_PORT:-13001}
DOZZLE_PORT=$(env_get DOZZLE_PORT); DOZZLE_PORT=${DOZZLE_PORT:-18080}
BARK_PORT=$(env_get BARK_PORT); BARK_PORT=${BARK_PORT:-18081}
LANDING_PORT=$(env_get LANDING_PORT); LANDING_PORT=${LANDING_PORT:-18082}

port_state() {
  local port="$1" name="$2"
  if (exec 3<>"/dev/tcp/127.0.0.1/${port}") 2>/dev/null; then
    echo "  ${port} (${name}): ЗАНЯТ"
    exec 3>&- 2>/dev/null || true
  else
    echo "  ${port} (${name}): свободен"
  fi
}
port_state "${AGENT_PORT}" "kwork-agent"
port_state "${KUMA_PORT}" "uptime-kuma"
port_state "${DOZZLE_PORT}" "dozzle"
port_state "${BARK_PORT}" "bark-server"
port_state "${LANDING_PORT}" "лендинг"

hr "вердикт: как встроиться"
case "${CADDY_MODE}" in
  systemd)
    echo "Caddy на хосте (systemd)."
    echo "  в .env: UPSTREAM_HOST=127.0.0.1"
    echo "  установка сайтов: ./scripts/caddy-config.sh --install"
    ;;
  docker)
    NETMODE=$(docker inspect "${CADDY_CONTAINER}" --format '{{.HostConfig.NetworkMode}}' 2>/dev/null)
    if [ "${NETMODE}" = "host" ]; then
      echo "Caddy в контейнере с network=host."
      echo "  в .env: UPSTREAM_HOST=127.0.0.1"
    else
      echo "Caddy в контейнере (${NETMODE}), 127.0.0.1 из него указывает на сам контейнер."
      echo "  варианты UPSTREAM_HOST:"
      echo "    host.docker.internal  (добавь Caddy extra_hosts: host.docker.internal:host-gateway)"
      echo "    $(docker network inspect bridge -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null)  (шлюз docker0)"
    fi
    echo "  установка сайтов: ./scripts/caddy-config.sh --install"
    ;;
  none)
    echo "Caddy не найден. Варианты:"
    echo "  a) поставить Caddy на хост и вернуться к ./scripts/caddy-config.sh"
    echo "  b) Caddy на другом сервере: UPSTREAM_HOST=<внешний IP этого хоста>,"
    echo "     открыть порты стека в firewall и проксировать на них"
    echo "  c) ничего не ставить: CADDY_MODE=docker — deploy.sh поднимет свой Caddy"
    echo "     (нужны свободные 80/443)"
    ;;
esac

hr "переменные для bootstrap"
echo "DEPLOY_USER=${DEPLOY_USER:-deploy}  SSH_PORT=${SSH_PORT:-22}"

#!/usr/bin/env bash
# Первичная настройка пустого VPS (Ubuntu 22.04/24.04).
# Запуск от root:  bash scripts/bootstrap.sh
# Переменные: DEPLOY_USER (по умолчанию deploy), SSH_PORT (по умолчанию 22).
set -euo pipefail

DEPLOY_USER="${DEPLOY_USER:-deploy}"
SSH_PORT="${SSH_PORT:-22}"

if [[ ${EUID} -ne 0 ]]; then
    echo "! Нужен root: sudo bash $0" >&2
    exit 1
fi

say() { printf '\n==> %s\n' "$1"; }

say "пакеты"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg git ufw fail2ban jq unattended-upgrades

say "часовой пояс"
timedatectl set-timezone Europe/Moscow

say "swap 2G (если ещё нет)"
if ! swapon --show | grep -q .; then
    fallocate -l 2G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
    echo 'vm.swappiness=10' >/etc/sysctl.d/99-swappiness.conf
    sysctl -q -w vm.swappiness=10
else
    echo "swap уже настроен"
fi

say "пользователь ${DEPLOY_USER}"
if ! id -u "${DEPLOY_USER}" >/dev/null 2>&1; then
    adduser --disabled-password --gecos "" "${DEPLOY_USER}"
    install -d -m 700 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" "/home/${DEPLOY_USER}/.ssh"
    if [[ -f /root/.ssh/authorized_keys ]]; then
        install -m 600 -o "${DEPLOY_USER}" -g "${DEPLOY_USER}" \
            /root/.ssh/authorized_keys "/home/${DEPLOY_USER}/.ssh/authorized_keys"
        SSH_KEYS_OK=1
    else
        SSH_KEYS_OK=0
        echo "! У root нет authorized_keys — ключ для ${DEPLOY_USER} нужно добавить вручную"
    fi
    echo "${DEPLOY_USER} ALL=(ALL) NOPASSWD:ALL" >"/etc/sudoers.d/${DEPLOY_USER}"
    chmod 440 "/etc/sudoers.d/${DEPLOY_USER}"
else
    echo "пользователь уже есть"
    SSH_KEYS_OK=$([[ -s "/home/${DEPLOY_USER}/.ssh/authorized_keys" ]] && echo 1 || echo 0)
fi

say "SSH: только ключи"
# Отключаем пароль и root-логин ТОЛЬКО если у deploy точно есть ключ,
# иначе можно остаться без доступа к серверу.
if [[ "${SSH_KEYS_OK}" == "1" ]]; then
    sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
    sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config
    if sshd -t; then
        systemctl reload ssh 2>/dev/null || systemctl reload sshd
        echo "готово (проверь вход новым пользователем до закрытия текущей сессии!)"
    else
        echo "! sshd_config не прошёл проверку — изменения не применены"
    fi
else
    echo "! Пропущено: сначала положи ключ в /home/${DEPLOY_USER}/.ssh/authorized_keys"
fi

say "firewall"
ufw allow "${SSH_PORT}/tcp" >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw --force enable >/dev/null
ufw status numbered | sed -n '1,12p'

say "fail2ban"
systemctl enable --now fail2ban >/dev/null
fail2ban-client status sshd 2>/dev/null | sed -n '1,5p' || true

say "Docker Engine из официального репозитория"
if ! command -v docker >/dev/null 2>&1; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
        >/etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
else
    echo "docker уже установлен: $(docker --version)"
fi
usermod -aG docker "${DEPLOY_USER}"

say "автообновления безопасности"
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
systemctl enable --now unattended-upgrades >/dev/null || true

say "готово"
cat <<EOF
Дальше — от пользователя ${DEPLOY_USER}:
  1) git clone <repo-url> ~/utilities && cd ~/utilities
  2) git clone <kwork-agent-url> services/kwork-agent
  3) cp .env.example .env && \$EDITOR .env && chmod 600 .env
  4) A-записи @, kwork, kuma, bark, logs → $(curl -fsS -m 5 https://ifconfig.me 2>/dev/null || echo '<IP сервера>')
  5) ./scripts/deploy.sh
EOF

#!/usr/bin/env bash
# Создаёт generated/dozzle-users.yml и перезапускает стек logs.
# Нужен ТОЛЬКО для DOZZLE_AUTH_MODE=simple. По умолчанию Dozzle работает через
# forward-proxy: логин один, его делает Caddy (заголовок Remote-User).
# Пароль: спрашивается скрытно (или через DOZZLE_PASSWORD для автоматизации).
#
# Использование:
#   ./scripts/dozzle-auth.sh                      # пользователь admin, спросит пароль
#   ./scripts/dozzle-auth.sh --user ops --email ops@example.ru --name "Ops"
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

USER_NAME="admin"
EMAIL=""
FULL_NAME="Administrator"

while (($#)); do
    case "$1" in
        --user) USER_NAME="${2:?}"; shift ;;
        --email) EMAIL="${2:?}"; shift ;;
        --name) FULL_NAME="${2:?}"; shift ;;
        -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
        *) die "неизвестный аргумент: $1" ;;
    esac
    shift
done

command -v docker >/dev/null || die "нужен docker"

if [[ -n "${DOZZLE_PASSWORD:-}" ]]; then
    PASSWORD="${DOZZLE_PASSWORD}"
else
    read -r -s -p "Пароль для ${USER_NAME}: " PASSWORD; echo
    read -r -s -p "Повтори: " PASSWORD2; echo
    [[ "${PASSWORD}" == "${PASSWORD2}" ]] || die "пароли не совпали"
fi
[[ ${#PASSWORD} -ge 8 ]] || die "пароль короче 8 символов"
[[ "${PASSWORD}" =~ ^[[:print:]]+$ ]] || die "пароль содержит непечатаемые символы"

mkdir -p generated
say "генерация users.yml"
# Пароль идёт через stdin, чтобы не попасть в историю команд и в ps.
# --password не передаём: Dozzle читает пароль из stdin (флаг -i обязателен).
printf '%s\n' "${PASSWORD}" | docker run --rm -i amir20/dozzle generate "${USER_NAME}" \
    --email "${EMAIL:-${USER_NAME}@localhost}" --name "${FULL_NAME}" \
    > generated/dozzle-users.yml 2>/tmp/dozzle-gen.err \
    || { cat /tmp/dozzle-gen.err >&2; die "dozzle generate не отработал"; }

[[ -s generated/dozzle-users.yml ]] || die "users.yml пустой"
grep -q "users:" generated/dozzle-users.yml || die "в users.yml нет секции users"
chmod 600 generated/dozzle-users.yml
echo "  готов: generated/dozzle-users.yml (${USER_NAME})"

say "перезапуск стека logs"
bash "scripts/stack.sh" logs update

say "проверка"
sleep 2
code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${DOZZLE_PORT:-18080}/" 2>/dev/null || echo 000)
echo "  GET / → ${code} (302/200 = страница логина доступна)"
cat <<EOF

Вход: https://logs.<домен>  (через Caddy) или http://127.0.0.1:${DOZZLE_PORT:-18080}
  логин: ${USER_NAME}
  пароль: тот, что ввёл

Если сменил пароль — просто запусти скрипт снова: файл перезапишется, стек
перезапустится. Настройки пользователя живут в томе dozzle-data.
EOF

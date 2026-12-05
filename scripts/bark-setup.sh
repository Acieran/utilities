#!/usr/bin/env bash
# Проверка своего Bark: жив ли сервер, валиден ли device_key, доходит ли пуш.
#
# Ключ НЕ выдаётся сервером «сам по себе»: его создаёт приложение Bark на iPhone
# в момент регистрации на твоём сервере. Случайная строка в .env не работает.
#
# Запуск: ./scripts/bark-setup.sh [--test]
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

TEST_PUSH=0
[[ "${1:-}" == "--test" ]] && TEST_PUSH=1

[[ -f .env ]] || die "нет .env"
set -a
# shellcheck disable=SC1091
. ./.env
set +a

PORT="${BARK_PORT:-18081}"
LOCAL="http://127.0.0.1:${PORT}"
PUBLIC="https://bark.${DOMAIN:-}"

say "сервер Bark"
if curl -fsS -m 5 "${LOCAL}/ping" >/dev/null 2>&1; then
    echo "  локально: ${LOCAL}/ping → ok"
else
    echo "  ! локально ${LOCAL}/ping не отвечает: подними стек — ./scripts/stack.sh bark up"
fi
if [[ -n "${DOMAIN:-}" ]] && curl -fsS -m 8 "${PUBLIC}/ping" >/dev/null 2>&1; then
    echo "  снаружи:  ${PUBLIC}/ping → ok"
else
    echo "  ? снаружи ${PUBLIC}/ping недоступен (DNS/Caddy ещё не настроены — это нормально на этом шаге)"
fi

say "device_key"
KEY="${BARK_DEVICE_KEY:-}"
if [[ -z "${KEY}" ]]; then
    echo "  в .env BARK_DEVICE_KEY пуст — см. инструкцию ниже"
elif [[ "${KEY}" == "placeholder"* || ${#KEY} -lt 12 ]]; then
    echo "  .env содержит заглушку «${KEY}» — это не ключ устройства"
else
    RESP=$(curl -sS -m 8 "${LOCAL}/register/${KEY}" 2>/dev/null || echo "")
    if printf '%s' "${RESP}" | grep -q '"code":200'; then
        echo "  ключ валиден: сервер знает это устройство"
    else
        echo "  ! сервер не знает ключ. Ответ: ${RESP:-пусто}"
        echo "    Причина: ключ выдаёт приложение Bark при регистрации на твоём сервере."
    fi
fi

if [[ "${TEST_PUSH}" == "1" ]]; then
    [[ -n "${KEY}" ]] || die "нечего тестировать: BARK_DEVICE_KEY пуст"
    say "тестовый пуш"
    BODY=$(printf '{"device_key":"%s","title":"kwork-agent","body":"проверка связи","group":"test"}' "${KEY}")
    RESP=$(curl -sS -m 10 -X POST "${LOCAL}/push" \
        -H 'Content-Type: application/json' -d "${BODY}" 2>/dev/null || echo "")
    if printf '%s' "${RESP}" | grep -q '"code":200'; then
        echo "  пуш отправлен — проверь телефон"
    else
        echo "  ! пуш не ушёл: ${RESP:-пусто}"
        echo "    Частые причины: ключ не зарегистрирован; сервер не достучался до APNs."
        echo "    Проверка APNs: ./scripts/smoke-net.sh (строка «APNs»)"
    fi
fi

cat <<EOF

Как получить ключ (делается один раз, на iPhone):
  1. Установи приложение Bark из App Store.
  2. В приложении: Server → ${PUBLIC}
     (для проверки без домена можно http://<IP-сервера>:${PORT})
  3. Приложение само зарегистрируется на сервере и покажет device key.
  4. Скопируй ключ в .env:  BARK_DEVICE_KEY=<ключ>
  5. Перезапусти получателей ключа:
       ./scripts/stack.sh kwork-agent update
       ./scripts/stack.sh monitoring update
  6. Проверь: ./scripts/bark-setup.sh --test

Почему нельзя придумать ключ: сервер хранит соответствие device_key ↔ APNs-token,
а APNs-token выдаёт Apple приложению. Без приложения пары не существует, и сервер
ответит «failed to get device token».
EOF

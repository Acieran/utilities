#!/usr/bin/env bash
# Диагностика TLS/ACME и бэкендов: что отвечает на 443, куда смотрит домен,
# жив ли сервис за Caddy. Только чтение.
# Запуск: ./scripts/diag-tls.sh kuma.acieran.ru
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

DOMAIN="${1:-}"
if [[ -z "${DOMAIN}" ]]; then
    echo "использование: $0 <домен>   (например: ./scripts/diag-tls.sh kuma.example.ru)" >&2
    exit 1
fi

say() { printf '\n==> %s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

BASE_DOMAIN=$(printf '%s' "${DOMAIN}" | awk -F. '{print $(NF-1) "." $NF}')
DNS_BAD=0
CERT_OK=0
BACKEND_DOWN=0
BACKEND_NAMES=""

say "сервер: публичный IP"
PUBLIC_IP=$(curl -fsS -m 8 https://ifconfig.me 2>/dev/null || curl -fsS -m 8 https://ipinfo.io/ip 2>/dev/null || echo "?")
echo "  ifconfig.me: ${PUBLIC_IP}"

say "DNS для ${DOMAIN}"
if have dig; then
    echo "  A:    $(dig +short A "${DOMAIN}" | tr '\n' ' ')"
    echo "  AAAA: $(dig +short AAAA "${DOMAIN}" | tr '\n' ' ')"
    echo "  NS:   $(dig +short NS "${BASE_DOMAIN}" 2>/dev/null | head -3 | tr '\n' ' ')"
else
    getent ahosts "${DOMAIN}" | awk '{print "  ", $1}' | sort -u
fi

# Домен должен указывать на этот сервер, иначе ACME бьёт мимо.
DNS_A=""
if have dig; then
    DNS_A=$(dig +short A "${DOMAIN}" 2>/dev/null | head -1)
fi
if [[ -z "${DNS_A}" ]]; then
    DNS_A=$(getent ahostsv4 "${DOMAIN}" 2>/dev/null | awk 'NR==1 {print $1}')
fi
if [[ -n "${DNS_A}" && "${PUBLIC_IP}" != "?" && "${PUBLIC_IP}" != "" ]]; then
    if [[ "${DNS_A}" != "${PUBLIC_IP}" ]]; then
        DNS_BAD=1
        printf '\n  ❌ A-запись %s ≠ публичный IP %s\n' "${DNS_A}" "${PUBLIC_IP}"
        printf '     Let'"'"'s Encrypt приходит не на этот сервер: правь DNS у регистратора.\n'
    else
        printf '\n  ✅ A-запись совпадает с публичным IP\n'
    fi
fi

say "кто слушает 80/443 на этом хосте"
if have ss; then
    ss -ltnp 2>/dev/null | awk 'NR==1 || $4 ~ /:(80|443)$/'
else
    echo "  ss нет"
fi

say "наши контейнеры"
if have docker; then
    docker ps --format '  {{.Names}}  {{.Image}}  {{.Ports}}' 2>/dev/null | grep -Ei 'caddy|nginx|traefik' \
        || echo "  caddy/nginx/traefik не запущены"
    if docker inspect caddy >/dev/null 2>&1; then
        echo "  caddy (наш стек): $(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' caddy)"
    fi
else
    echo "  docker нет"
fi

say "кто ещё претендует на 80/443"
if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet caddy 2>/dev/null; then
        echo "  systemd caddy: АКТИВЕН (второй Caddy рядом с контейнерным?)"
    else
        echo "  systemd caddy: не активен"
    fi
fi
pgrep -a caddy 2>/dev/null | sed 's/^/  процесс: /' || true
if have docker; then
    docker port caddy 2>/dev/null | sed 's/^/  caddy: /' || true
    echo "  конфликты портов в логах:"
    docker logs caddy 2>&1 | grep -i "address already in use\|bind" | tail -3 | sed 's/^/    /' || echo "    нет"
fi

say "HTTP-01 (порт 80)"
http_probe() {
    local host="$1" label="$2" code
    code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' \
        -H "Host: ${DOMAIN}" "http://${host}/.well-known/acme-challenge/diag-probe" 2>/dev/null || true)
    code=${code:-000}
    case "${code}" in
        200|404)          echo "  ${label}: ${code} — Caddy (challenge не найден — норма для пробы)";;
        301|302|307|308)  echo "  ${label}: ${code} — Caddy, редирект HTTP→HTTPS (норма)";;
        500|502|503)      echo "  ${label}: ${code} — отвечает НЕ Caddy (прокси/панель/приложение)";;
        000)              echo "  ${label}: нет соединения";;
        *)                echo "  ${label}: ${code}";;
    esac
}
http_probe 127.0.0.1 "локально"
[[ "${PUBLIC_IP}" != "?" && -n "${PUBLIC_IP}" ]] && http_probe "${PUBLIC_IP}" "по публичному IP"

say "сертификат на домене"
CERT_SUBJECT=""
if have openssl; then
    CERT_SUBJECT=$(echo | timeout 10 openssl s_client -connect "${DOMAIN}:443" \
        -servername "${DOMAIN}" 2>/dev/null | grep -i "^subject=" | head -1)
    echo | timeout 10 openssl s_client -connect "${DOMAIN}:443" -servername "${DOMAIN}" 2>/dev/null \
        | grep -E "^(subject|issuer)=" | sed 's/^/  /' || true
    if [[ -n "${CERT_SUBJECT}" && "${CERT_SUBJECT}" == *"${DOMAIN}"* ]]; then
        CERT_OK=1
        echo "  ✅ сертификат выписан на ${DOMAIN}"
    elif [[ -n "${CERT_SUBJECT}" ]]; then
        printf '  ❌ сертификат чужого домена (%s) — на IP отвечает парковка/хостинг\n' "${CERT_SUBJECT#subject=}"
    else
        echo "  сертификата нет (TLS не отвечает)"
    fi
else
    echo "  openssl не установлен"
fi

say "ALPN acme-tls/1 (нужен ТОЛЬКО в момент выпуска)"
if [[ "${CERT_OK}" == "1" ]]; then
    echo "  пропущено: сертификат уже выпущен, challenge не выполняется"
else
    probe() {
        local host="$1" label="$2" out
        out=$(echo | timeout 10 openssl s_client -connect "${host}:443" -servername "${DOMAIN}" \
            -alpn acme-tls/1 2>&1)
        local alpn
        alpn=$(printf '%s' "${out}" | grep -i "ALPN protocol" | head -1)
        echo "  ${label}: ${alpn:-ALPN не согласован}"
    }
    probe 127.0.0.1 "локально"
    [[ "${PUBLIC_IP}" != "?" && -n "${PUBLIC_IP}" ]] && probe "${PUBLIC_IP}" "по публичному IP"
    echo "  «не согласован» здесь — норма, если challenge сейчас не идёт."
fi

say "приложения за Caddy"
for pair in "kwork:kwork-agent" "kuma:uptime-kuma" "logs:dozzle" "bark:bark-server"; do
    sub="${pair%%:*}"; container="${pair#*:}"; host="${sub}.${BASE_DOMAIN}"
    state="нет контейнера"
    if have docker; then
        st=$(docker inspect -f '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' "${container}" 2>/dev/null || true)
        [[ -n "${st}" ]] && state="${st}"
    fi
    code=$(curl -sk -o /dev/null -m 8 -w '%{http_code}' "https://${host}/" 2>/dev/null || true)
    code=${code:-000}
    case "${code}" in
        200|302|303|401) note="ok${code:+ ($code)}";;
        502|503|504)
            note="НЕТ БЭКЕНДА (${container}: ${state})"
            BACKEND_DOWN=1
            BACKEND_NAMES="${BACKEND_NAMES} ${sub}"
            ;;
        000) note="нет ответа"; BACKEND_DOWN=1; BACKEND_NAMES="${BACKEND_NAMES} ${sub}";;
        *)   note="код ${code}";;
    esac
    printf '  %-6s https://%-24s %-4s %s\n' "${sub}" "${host}" "${code}" "${note}"
done

say "последние ошибки Caddy"
docker logs --tail=200 caddy 2>&1 | grep -Ei "acme|tls|certificate" | tail -5 | sed 's/^/  /' || echo "  логов нет"

say "вердикт"
if [[ "${DNS_BAD}" == "1" ]]; then
    cat <<'EOF'
  ❌ Главная причина: домен указывает не на этот сервер.
     Правь A-записи у регистратора на публичный IP из шапки, подожди TTL,
     затем: docker restart caddy
EOF
elif [[ "${CERT_OK}" == "1" && "${BACKEND_DOWN}" == "0" ]]; then
    cat <<'EOF'
  ✅ Всё на месте: домен совпадает, сертификат выпущен, приложения отвечают.
     Код 401 у kwork/kuma/logs — это basic auth Caddy, а не ошибка.
     Вход: BASIC_AUTH_USER из .env и пароль, чей bcrypt-хэш лежит в BASIC_AUTH_HASH.
     Если пароль забыт — пересоздай хэш и перегенерируй конфиг:
       docker run --rm caddy:2.8-alpine caddy hash-password --plaintext 'пароль'
       (в .env, в ОДИНАРНЫХ кавычках) ./scripts/caddy-config.sh --install
EOF
elif [[ "${CERT_OK}" != "1" ]]; then
    cat <<'EOF'
  ❌ Сертификата нет. Смотри по порядку:
    • A-запись совпадает? (строка выше) — если нет, правь DNS;
    • HTTP-01 вернул 500/502 → на 80 стоит не Caddy (панель/прокси/приложение);
    • ALPN «не согласован» при идущем challenge → на 443 другой TLS-сервер;
    • Cloudflare-прокси (A-записи 104.x/172.x) ломает и HTTP-01, и TLS-ALPN.
EOF
    if [[ "${BACKEND_DOWN}" == "1" ]]; then
        printf '  Дополнительно не отвечают приложения:%s\n' "${BACKEND_NAMES}"
    fi
else
    cat <<EOF
  ❌ TLS в порядке, но приложения не отвечают:${BACKEND_NAMES}
     Подними стеки: ./scripts/status.sh, затем ./scripts/stack.sh <name> up
     (kwork-agent, monitoring, bark, logs) или всё: ./scripts/deploy.sh
     Caddy в этом случае отдаёт 502 — сертификат у него уже есть.
EOF
fi

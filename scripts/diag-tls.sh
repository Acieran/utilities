#!/usr/bin/env bash
# Диагностика TLS/ACME: кто реально отвечает на 443 и что видит внешний мир.
# Только чтение. Запуск: ./scripts/diag-tls.sh kuma.acieran.ru
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

DOMAIN="${1:-}"
if [[ -z "${DOMAIN}" ]]; then
    echo "использование: $0 <домен>   (например: ./scripts/diag-tls.sh kuma.example.ru)" >&2
    exit 1
fi

say() { printf '\n==> %s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

say "сервер: публичный IP"
PUBLIC_IP=$(curl -fsS -m 8 https://ifconfig.me 2>/dev/null || curl -fsS -m 8 https://ipinfo.io/ip 2>/dev/null || echo "?")
echo "  ifconfig.me: ${PUBLIC_IP}"

say "DNS для ${DOMAIN}"
if have dig; then
    echo "  A:    $(dig +short A "${DOMAIN}" | tr '\n' ' ')"
    echo "  AAAA: $(dig +short AAAA "${DOMAIN}" | tr '\n' ' ')"
    echo "  NS:   $(dig +short NS "${DOMAIN}" 2>/dev/null | head -3 | tr '\n' ' ')"
else
    getent ahosts "${DOMAIN}" | awk '{print "  ", $1}' | sort -u
fi

# Главная проверка: домен должен указывать на этот сервер, иначе ACME бьёт мимо.
DNS_A=""
if have dig; then
    DNS_A=$(dig +short A "${DOMAIN}" 2>/dev/null | head -1)
fi
# dig молчит, если DNS/UDP недоступен — пробуем системный резолвер.
if [[ -z "${DNS_A}" ]]; then
    DNS_A=$(getent ahostsv4 "${DOMAIN}" 2>/dev/null | awk 'NR==1 {print $1}')
fi
if [[ -n "${DNS_A}" && "${PUBLIC_IP}" != "?" && "${PUBLIC_IP}" != "" ]]; then
    if [[ "${DNS_A}" != "${PUBLIC_IP}" ]]; then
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
        echo "  env ACME: $(docker exec caddy printenv 2>/dev/null | grep -i acme | tr '\n' ' ')"
    fi
else
    echo "  docker нет"
fi

say "кто ещё претендует на 80/443"
if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet caddy 2>/dev/null; then
        echo "  systemd caddy: АКТИВЕН (второй Caddy рядом с контейнерным?)"
        systemctl show caddy -p MainPID --value 2>/dev/null | sed 's/^/  main pid: /'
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

say "HTTP-01 (порт 80): отвечает ли Caddy на challenge"
http_probe() {
    local host="$1" label="$2" code
    code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' \
        -H "Host: ${DOMAIN}" "http://${host}/.well-known/acme-challenge/diag-probe" 2>/dev/null || true)
    code=${code:-000}
    case "${code}" in
        200|404) echo "  ${label}: ${code} — отвечает Caddy (404 = challenge не найден, это норма для пробы)";;
        500|502|503) echo "  ${label}: ${code} — отвечает НЕ Caddy (прокси/панель/приложение)";;
        000) echo "  ${label}: нет соединения";;
        *) echo "  ${label}: ${code}";;
    esac
}
http_probe 127.0.0.1 "локально"
[[ "${PUBLIC_IP}" != "?" && -n "${PUBLIC_IP}" ]] && http_probe "${PUBLIC_IP}" "по публичному IP"

say "ALPN-проверка (то, на чём падает Let's Encrypt)"
probe() {
    local host="$1" label="$2"
    if ! have openssl; then
        echo "  ${label}: openssl не установлен"
        return
    fi
    local out
    out=$(echo | timeout 10 openssl s_client -connect "${host}:443" -servername "${DOMAIN}" \
        -alpn acme-tls/1 2>&1)
    local alpn subject issuer
    alpn=$(printf '%s' "${out}" | grep -i "ALPN protocol" | head -1)
    subject=$(printf '%s' "${out}" | grep -i "^subject=" | head -1)
    issuer=$(printf '%s' "${out}" | grep -i "^issuer=" | head -1)
    echo "  ${label}: ${alpn:-ALPN не согласован} | ${subject:-нет сертификата} | ${issuer}"
}

probe 127.0.0.1 "локально"
[[ "${PUBLIC_IP}" != "?" && "${PUBLIC_IP}" != "" ]] && probe "${PUBLIC_IP}" "по публичному IP"

say "что за сертификат отдаёт домен"
if have curl; then
    echo | timeout 10 openssl s_client -connect "${DOMAIN}:443" -servername "${DOMAIN}" 2>/dev/null \
        | grep -E "^(subject|issuer)=" | sed 's/^/  /' || echo "  не удалось получить сертификат"
    CERT_SUBJECT=$(echo | timeout 10 openssl s_client -connect "${DOMAIN}:443" -servername "${DOMAIN}" 2>/dev/null \
        | grep -i "^subject=" | head -1)
    BASE_DOMAIN=$(printf '%s' "${DOMAIN}" | awk -F. '{print $(NF-1) "." $NF}')
    if [[ -n "${CERT_SUBJECT}" && "${CERT_SUBJECT}" != *"${BASE_DOMAIN}"* ]]; then
        printf '  ❌ сертификат чужого домена (%s) — на этом IP отвечает парковка/хостинг\n' "${CERT_SUBJECT#subject=}"
    fi
fi

say "приложения за Caddy (сертификат может быть, а бэкенда нет)"
# Достраиваем базовый домен: из kuma.acieran.ru получаем acieran.ru.
BASE_DOMAIN=$(printf '%s' "${DOMAIN}" | awk -F. '{print $(NF-1) "." $NF}')
for pair in "kwork:${BASE_DOMAIN}:kwork-agent" "kuma:${BASE_DOMAIN}:uptime-kuma" \
            "logs:${BASE_DOMAIN}:dozzle" "bark:${BASE_DOMAIN}:bark-server"; do
    sub="${pair%%:*}"; rest="${pair#*:}"; container="${rest#*:}"
    state="нет контейнера"
    if have docker; then
        st=$(docker inspect -f '{{.State.Status}}{{if .State.Health}}/{{.State.Health.Status}}{{end}}' "${container}" 2>/dev/null || true)
        [[ -n "${st}" ]] && state="${st}"
    fi
    code=$(curl -sk -o /dev/null -m 8 -w '%{http_code}' "https://${sub}.${BASE_DOMAIN}/" 2>/dev/null || true)
    case "${code:-000}" in
        200|302|303|401) note="ok";;
        502|503|504)     note="НЕТ БЭКЕНДА (${container}: ${state})";;
        000)             note="нет ответа";;
        *)               note="код ${code}";;
    esac
    printf '  %-6s https://%-22s %-4s %s\n' "${sub}" "${sub}.${BASE_DOMAIN}" "${code:-000}" "${note}"
done

say "последние ошибки Caddy"
docker logs --tail=200 caddy 2>&1 | grep -Ei "acme|tls|certificate" | tail -6 | sed 's/^/  /' || echo "  логов нет"

say "вердикт"
cat <<'EOF'
  ALPN acme-tls/1 согласован + сертификат от Caddy → challenge должен проходить.
  HTTP-01 вернул 500/502 → на 80 стоит не Caddy: панель, второй прокси или
  приложение. Тогда и tls-alpn-01 провалится по той же причине.
  ALPN не согласован → на 443 стоит ДРУГОЙ TLS-сервер, и Let's Encrypt видит его:
    • панель/прокси (nginx, Plesk, Hestia, traefik) держит 443;
    • второй Caddy (системный и контейнерный одновременно);
    • Cloudflare в режиме прокси (DNS-записи 104.x/172.x, NS cloudflare);
    • DNS указывает на другой IP, а не на этот сервер.
  Проверь вывод выше: A-запись должна совпадать с публичным IP, а ALPN — согласовываться.
EOF

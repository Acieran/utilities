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
fi

say "последние ошибки Caddy"
docker logs --tail=200 caddy 2>&1 | grep -Ei "acme|tls|certificate" | tail -6 | sed 's/^/  /' || echo "  логов нет"

say "вердикт"
cat <<'EOF'
  ALPN acme-tls/1 согласован + сертификат от Caddy → challenge должен проходить.
  ALPN не согласован → на 443 стоит ДРУГОЙ TLS-сервер, и Let's Encrypt видит его:
    • панель/прокси (nginx, Plesk, Hestia, traefik) держит 443;
    • второй Caddy (системный и контейнерный одновременно);
    • Cloudflare в режиме прокси (DNS-записи 104.x/172.x, NS cloudflare);
    • DNS указывает на другой IP, а не на этот сервер.
  Проверь вывод выше: A-запись должна совпадать с публичным IP, а ALPN — согласовываться.
EOF

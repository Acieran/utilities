#!/usr/bin/env bash
# Приёмочная проверка платформы: отвечает на вопрос «мы закончили?».
# Только чтение (кроме чтения файлов), ничего не меняет.
# Запуск: ./scripts/acceptance.sh
# Код возврата: 0 — всё автоматическое зелёное, 1 — есть ❌.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PASS=0; FAIL=0; WARN=0
ok()   { printf '  ✅ %s\n' "$1"; PASS=$((PASS + 1)); }
bad()  { printf '  ❌ %s\n' "$1"; FAIL=$((FAIL + 1)); }
warn() { printf '  ⚠️  %s\n' "$1"; WARN=$((WARN + 1)); }
section() { printf '\n== %s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

[[ -f .env ]] || { echo "! нет .env — нечего проверять" >&2; exit 2; }
set -a
# shellcheck disable=SC1091
. ./.env
set +a

DOMAIN="${DOMAIN:?DOMAIN не задан}"
BIND_HOST="${BIND_HOST:-127.0.0.1}"
PUBLIC_IP=$(curl -fsS -m 8 https://ifconfig.me 2>/dev/null || echo "?")
BASE="${DOMAIN}"

section "1. Секреты"
PERMS=$(stat -c '%a' .env 2>/dev/null || echo "?")
[[ "${PERMS}" == "600" ]] && ok ".env: права 600" || bad ".env: права ${PERMS}, нужно 600"
if git rev-parse --git-dir >/dev/null 2>&1 && git ls-files --error-unmatch .env >/dev/null 2>&1; then
    bad ".env попал в git"
else
    ok ".env не в git"
fi

section "2. DNS"
for sub in "" kwork kuma bark logs; do
    host="${sub:+${sub}.}${BASE}"
    a=$(getent ahostsv4 "${host}" 2>/dev/null | awk 'NR==1 {print $1}')
    if [[ "${a}" == "${PUBLIC_IP}" ]]; then
        ok "${host} → ${a}"
    else
        bad "${host} → ${a:-нет ответа}, ждали ${PUBLIC_IP}"
    fi
done

section "3. Порты 80/443"
if have ss; then
    OWNER=$(ss -ltnp 2>/dev/null | awk '$4 ~ /:443$/')
    if printf '%s' "${OWNER}" | grep -qE 'docker-proxy|caddy'; then
        ok "443 занят Caddy/docker-proxy"
    else
        bad "443 занят не Caddy: ${OWNER:-никто не слушает}"
    fi
else
    warn "ss не установлен — порты не проверены"
fi
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet caddy 2>/dev/null; then
    bad "systemd caddy активен одновременно с контейнерным"
else
    ok "второго Caddy нет"
fi

section "4. Сертификаты"
for sub in "" kwork kuma bark logs; do
    host="${sub:+${sub}.}${BASE}"
    issuer=$(echo | timeout 10 openssl s_client -connect "${host}:443" -servername "${host}" 2>/dev/null \
        | grep -i '^issuer=' | head -1)
    if printf '%s' "${issuer}" | grep -qi "staging"; then
        bad "${host}: сертификат от staging CA — браузеры не примут"
    elif printf '%s' "${issuer}" | grep -qi "let's encrypt"; then
        ok "${host}: Let's Encrypt"
    else
        bad "${host}: ${issuer:-сертификат не получен}"
    fi
done

section "5. Сайты отвечают"
site_code() {
    local host="$1" expect="$2" code
    code=$(curl -sk -o /dev/null -m 8 -w '%{http_code}' "https://${host}/" 2>/dev/null || true)
    code=${code:-000}
    if [[ "|${expect}|" == *"|${code}|"* ]]; then
        ok "${host}: ${code}"
    else
        bad "${host}: ${code} (ждали ${expect})"
    fi
}
site_code "${BASE}" "200|301|302|401"
site_code "kwork.${BASE}" "200|302|401"
site_code "kuma.${BASE}" "200|302|401"
site_code "logs.${BASE}" "200|302|401"
site_code "bark.${BASE}" "200"

section "6. Контейнеры"
for c in kwork-agent uptime-kuma bark-server dozzle utilities-landing; do
    state=$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || true)
    if [[ "${state}" == "running" ]]; then
        ok "${c}: running"
    else
        bad "${c}: ${state:-нет контейнера}"
    fi
done
if docker inspect caddy >/dev/null 2>&1; then
    state=$(docker inspect -f '{{.State.Status}}' caddy 2>/dev/null)
    [[ "${state}" == "running" ]] && ok "caddy: running" || bad "caddy: ${state}"
fi
for c in kwork-agent uptime-kuma bark-server dozzle utilities-landing; do
    docker inspect "${c}" >/dev/null 2>&1 || continue
    rp=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "${c}" 2>/dev/null)
    [[ "${rp}" == "unless-stopped" || "${rp}" == "always" ]] \
        && ok "${c}: restart ${rp}" \
        || bad "${c}: restart ${rp:-no} (нужно unless-stopped)"
done

section "7. Здоровье приложений"
code=$(curl -fsS -o /dev/null -m 8 -w '%{http_code}' "http://${BIND_HOST}:${AGENT_PORT:-18099}/api/health" 2>/dev/null || true)
[[ "${code}" == "200" ]] && ok "kwork-agent /api/health 200" || bad "kwork-agent /api/health ${code:-000}"
code=$(curl -fsS -o /dev/null -m 8 -w '%{http_code}' "http://${BIND_HOST}:${BARK_PORT:-18081}/healthz" 2>/dev/null || true)
[[ "${code}" == "200" ]] && ok "bark-server /healthz 200" || bad "bark-server /healthz ${code:-000}"
if docker exec kwork-agent python -m kwork_agent doctor >/tmp/acc-doctor.txt 2>&1; then
    ok "kwork-agent doctor: без ошибок"
else
    bad "kwork-agent doctor нашёл ошибки (см. /tmp/acc-doctor.txt)"
fi

section "8. Внешняя сеть (то, без чего стек не работает)"
check_url() {
    local name="$1" url="$2" expect="$3" code
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$url" 2>/dev/null || true)
    code=${code:-000}
    [[ "|${expect}|" == *"|${code}|"* ]] && ok "${name}: ${code}" || bad "${name}: ${code} (ждали ${expect})"
}
check_url "Kwork" "https://kwork.ru/projects" "200"
check_url "Docker Hub" "https://registry-1.docker.io/v2/" "200|401"
check_url "APNs" "https://api.push.apple.com/" "405|403|200"

section "9. Бэкапы"
latest=$(ls -1t backups/kwork-agent-backup-*.tar.gz 2>/dev/null | head -1)
if [[ -n "${latest}" ]]; then
    ok "локальный бэкап: $(basename "${latest}")"
    if docker exec kwork-agent python -m kwork_agent backup --check \
        "/app/data/backups/$(basename "${latest}")" >/dev/null 2>&1; then
        ok "архив проходит проверку целостности"
    else
        bad "архив не прошёл backup --check"
    fi
else
    warn "нет локальных бэкапов (./scripts/backup.sh)"
fi
if [[ -n "${RESTIC_REPOSITORY:-}" ]]; then
    ok "restic настроен"
else
    warn "restic не настроен — офсайт-бэкапа нет"
fi
ls backups/kuma-data-*.tgz >/dev/null 2>&1 \
    && ok "есть бэкап Kuma" \
    || warn "нет бэкапа Kuma (./scripts/backup-kuma.sh)"

section "10. Бэклог: открытые P0"
if [[ -f docs/BACKLOG.md ]]; then
    open_p0=$(grep -E '^\| [A-Z]+-[0-9]+ \| P0 \|' docs/BACKLOG.md | grep -c 'открыт' || true)
    [[ "${open_p0}" == "0" ]] && ok "открытых P0 нет" || bad "открытых P0: ${open_p0}"
else
    warn "нет docs/BACKLOG.md"
fi

section "11. Фоновый воркер задач"
if docker inspect worker >/dev/null 2>&1; then
    for c in worker worker-agent; do
        state=$(docker inspect -f '{{.State.Status}}' "${c}" 2>/dev/null || true)
        [[ "${state}" == "running" ]] && ok "${c}: running" || bad "${c}: ${state:-нет контейнера}"
    done
    if docker exec worker sh -c 'test -n "$WORKER_GH_TOKEN"' 2>/dev/null; then
        ok "WORKER_GH_TOKEN задан"
    else
        bad "WORKER_GH_TOKEN пуст"
    fi
    if docker inspect worker-agent --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | grep -q '^DEEPSEEK_API_KEY=.'; then
        ok "DEEPSEEK_API_KEY задан агенту"
    else
        bad "DEEPSEEK_API_KEY пуст у worker-agent"
    fi
else
    warn "стек worker не развёрнут (./scripts/stack.sh worker update)"
fi

printf '\n== Итог\n'
printf '  ✅ %s   ❌ %s   ⚠️  %s\n' "${PASS}" "${FAIL}" "${WARN}"
if [[ "${FAIL}" -gt 0 ]]; then
    printf '\nПлатформа НЕ готова: сначала закрой ❌.\n'
    exit 1
fi
cat <<'EOF'

Автоматические проверки пройдены. Осталось ручное (см. docs/DEFINITION.md):
  1) тест алерта: docker stop kwork-agent → пуш в Bark ≤ 2 мин → docker start
  2) тест пуша из агента: docker exec kwork-agent python -m kwork_agent notify-test
  3) restore drill: развернуть бэкап в отдельный том и сверить число заказов
  4) reboot: перезагрузить сервер и убедиться, что стек поднялся сам
EOF

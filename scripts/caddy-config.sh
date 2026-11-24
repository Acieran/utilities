#!/usr/bin/env bash
# Генерирует фрагмент Caddyfile для УЖЕ существующего Caddy на хосте.
# Стек сам входом не управляет: Caddy держит 80/443, мы отдаём сервисы на loopback.
#
# Использование:
#   ./scripts/caddy-config.sh              # только сгенерировать и показать инструкции
#   ./scripts/caddy-config.sh --install    # установить в конфиг Caddy и перезагрузить
#   ./scripts/caddy-config.sh --install --yes   # без подтверждения (для автоматизации)
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

INSTALL=0
ASSUME_YES=0
for arg in "$@"; do
    case "${arg}" in
        --install) INSTALL=1 ;;
        --yes|-y) ASSUME_YES=1 ;;
        -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
        *) die "неизвестный аргумент: ${arg}" ;;
    esac
done

[[ -f .env ]] || die "нет .env: cp .env.example .env и заполни"
set -a
# shellcheck disable=SC1091
. ./.env
set +a

: "${DOMAIN:?DOMAIN не задан в .env}"
: "${BASIC_AUTH_USER:?BASIC_AUTH_USER не задан}"
: "${BASIC_AUTH_HASH:?BASIC_AUTH_HASH не задан (в одинарных кавычках!)}"

UPSTREAM_HOST="${UPSTREAM_HOST:-127.0.0.1}"
AUTH_DIRECTIVE="${CADDY_AUTH_DIRECTIVE:-basic_auth}"
TEMPLATE="caddy/utilities.caddy.tmpl"
OUT="generated/utilities.caddy"

[[ -f "${TEMPLATE}" ]] || die "нет шаблона ${TEMPLATE}"

say "генерация ${OUT}"
mkdir -p generated
python3 - "$TEMPLATE" "$OUT" <<'PY'
import os
import sys

template_path, out_path = sys.argv[1], sys.argv[2]
text = open(template_path, encoding="utf-8").read()
mapping = {
    "{{DOMAIN}}": os.environ["DOMAIN"],
    "{{AUTH_USER}}": os.environ["BASIC_AUTH_USER"],
    "{{AUTH_HASH}}": os.environ["BASIC_AUTH_HASH"],
    "{{AUTH_DIRECTIVE}}": os.environ.get("CADDY_AUTH_DIRECTIVE", "basic_auth"),
    "{{UPSTREAM_HOST}}": os.environ.get("UPSTREAM_HOST", "127.0.0.1"),
    "{{PORT_AGENT}}": os.environ.get("AGENT_PORT", "18099"),
    "{{PORT_KUMA}}": os.environ.get("KUMA_PORT", "13001"),
    "{{PORT_DOZZLE}}": os.environ.get("DOZZLE_PORT", "18080"),
    "{{PORT_BARK}}": os.environ.get("BARK_PORT", "18081"),
    "{{PORT_LANDING}}": os.environ.get("LANDING_PORT", "18082"),
}
for key, value in mapping.items():
    text = text.replace(key, value)
open(out_path, "w", encoding="utf-8").write(text)
print(f"  {len(mapping)} подстановок, upstream {mapping['{{UPSTREAM_HOST}}']}")
PY

say "проверка синтаксиса"
if command -v caddy >/dev/null 2>&1; then
    caddy validate --config "${OUT}" --adapter caddyfile >/dev/null 2>&1 \
        && echo "  caddy validate: OK" \
        || die "caddy validate не прошёл — см. вывод: caddy validate --config ${OUT} --adapter caddyfile"
elif command -v docker >/dev/null 2>&1; then
    docker run --rm -v "${PWD}/generated:/cfg:ro" caddy:2.8-alpine \
        caddy validate --config /cfg/utilities.caddy --adapter caddyfile >/dev/null 2>&1 \
        && echo "  caddy validate (docker): OK" \
        || echo "  ! проверить не удалось (нет локального caddy и образа) — проверь на сервере"
else
    echo "  ! ни caddy, ни docker не найдены — синтаксис не проверен"
fi

# --- определение существующего Caddy --------------------------------------
MODE="none"
CADDY_SERVICE=""
CADDY_CONTAINER=""
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet caddy 2>/dev/null; then
    MODE="systemd"
fi
if [[ "${MODE}" == "none" ]] && command -v docker >/dev/null 2>&1; then
    CADDY_CONTAINER=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
        | awk 'tolower($2) ~ /caddy/ {print $1; exit}')
    [[ -n "${CADDY_CONTAINER}" ]] && MODE="docker"
fi

cat <<EOF

Фрагмент готов: ${OUT}
Upstream: ${UPSTREAM_HOST}:${AGENT_PORT:-18099} и т.д.
Режим обнаруженного Caddy: ${MODE}
EOF

print_manual() {
    cat <<EOF

Подключение вручную (безопасный путь, 3 шага):
  1) sudo mkdir -p /etc/caddy/conf.d
  2) sudo cp ${OUT} /etc/caddy/conf.d/utilities.caddy
  3) в /etc/caddy/Caddyfile добавь одну строку:
        import /etc/caddy/conf.d/utilities.caddy
     проверить и применить:
        sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
        sudo systemctl reload caddy
EOF
}

confirm() {
    [[ "${ASSUME_YES}" == "1" ]] && return 0
    read -r -p "$1 [y/N] " answer
    [[ "${answer}" == "y" || "${answer}" == "Y" ]]
}

if [[ "${INSTALL}" != "1" ]]; then
    print_manual
    exit 0
fi

case "${MODE}" in
    systemd)
        say "установка в системный Caddy"
        confirm "Записать в /etc/caddy/conf.d и перезагрузить Caddy?" || die "отменено"
        sudo mkdir -p /etc/caddy/conf.d
        sudo cp "${OUT}" /etc/caddy/conf.d/utilities.caddy
        MAIN=/etc/caddy/Caddyfile
        [[ -f "${MAIN}" ]] || die "не найден ${MAIN}"
        if ! grep -q "conf.d/utilities.caddy" "${MAIN}"; then
            sudo cp "${MAIN}" "${MAIN}.bak.$(date +%Y%m%d-%H%M%S)"
            printf '\n# utilities-stack: сайты из conf.d/utilities.caddy\nimport /etc/caddy/conf.d/utilities.caddy\n' \
                | sudo tee -a "${MAIN}" >/dev/null
            echo "  импорт добавлен в ${MAIN} (бэкап рядом)"
        else
            echo "  импорт уже есть"
        fi
        sudo caddy validate --config "${MAIN}" --adapter caddyfile >/dev/null \
            || die "валидация не прошла — правь ${MAIN} вручную, бэкап рядом"
        sudo systemctl reload caddy
        echo "  Caddy перезагружен"
        ;;
    docker)
        say "установка в Caddy-контейнер ${CADDY_CONTAINER}"
        CONFIG_MOUNT=$(docker inspect "${CADDY_CONTAINER}" \
            --format '{{range .Mounts}}{{.Source}}=>{{.Destination}} {{end}}' 2>/dev/null \
            | tr ' ' '\n' | grep -E '/Caddyfile(=>|$)' | head -1)
        if [[ -z "${CONFIG_MOUNT}" ]]; then
            print_manual
            die "не смог определить, где лежит Caddyfile контейнера — сделай вручную"
        fi
        HOST_CFG="${CONFIG_MOUNT%%=>*}"
        CONTAINER_CFG="${CONFIG_MOUNT##*=>}"
        HOST_DIR="$(dirname "${HOST_CFG}")"
        CONTAINER_DIR="$(dirname "${CONTAINER_CFG}")"
        confirm "Положить рядом ${HOST_CFG} и перезагрузить контейнер ${CADDY_CONTAINER}?" || die "отменено"
        cp "${OUT}" "${HOST_DIR}/utilities.caddy"
        if ! grep -q "utilities.caddy" "${HOST_CFG}"; then
            cp "${HOST_CFG}" "${HOST_CFG}.bak.$(date +%Y%m%d-%H%M%S)"
            printf '\n# utilities-stack\nimport %s/utilities.caddy\n' "${CONTAINER_DIR}" >>"${HOST_CFG}"
        fi
        docker exec "${CADDY_CONTAINER}" caddy validate \
            --config "${CONTAINER_CFG}" --adapter caddyfile >/dev/null \
            || die "валидация не прошла — правь ${HOST_CFG} вручную"
        docker exec "${CADDY_CONTAINER}" caddy reload --config "${CONTAINER_CFG}"
        echo "  Caddy в контейнере перезагружен"
        ;;
    *)
        print_manual
        die "Caddy не найден (ни systemd, ни docker) — установка пропущена"
        ;;
esac

cat <<EOF

Дальше:
  - A-записи ${DOMAIN}, kwork.${DOMAIN}, kuma.${DOMAIN}, bark.${DOMAIN}, logs.${DOMAIN}
    должны указывать на этот сервер;
  - проверка: curl -fsSI https://kwork.${DOMAIN}  (ожидаем 401 без пароля)
EOF

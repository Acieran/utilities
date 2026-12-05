#!/usr/bin/env bash
# Конфиг входа для ДВУХ сценариев:
#   external — Caddy на сервере УЖЕ есть (systemd или чужой контейнер):
#              генерируем фрагмент и подключаем его к чужому конфигу;
#   docker   — Caddy НЕТ: поднимаем свой стек stacks/caddy с полным Caddyfile.
#
# Режим: CADDY_MODE=auto|external|docker в .env (auto: есть Caddy — external,
# нет — docker). Переопределяется флагом --mode.
#
# Использование:
#   ./scripts/caddy-config.sh                      # сгенерировать и показать инструкции
#   ./scripts/caddy-config.sh --install             # применить (в auto-режиме)
#   ./scripts/caddy-config.sh --mode docker --install
#   ./scripts/caddy-config.sh --mode external --install --yes
set -euo pipefail
cd "$(dirname "$0")/.."

say() { printf '\n==> %s\n' "$1"; }
die() { printf '! %s\n' "$1" >&2; exit 1; }

INSTALL=0
ASSUME_YES=0
PRINT_MODE=0
MODE_FLAG=""
while (($#)); do
    case "$1" in
        --install) INSTALL=1 ;;
        --yes|-y) ASSUME_YES=1 ;;
        --print-mode) PRINT_MODE=1 ;;
        --mode) MODE_FLAG="${2:?--mode требует значение}"; shift ;;
        --mode=*) MODE_FLAG="${1#*=}" ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) die "неизвестный аргумент: $1" ;;
    esac
    shift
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
ACME_EMAIL="${ACME_EMAIL:-}"
TEMPLATE="caddy/utilities.caddy.tmpl"
[[ -f "${TEMPLATE}" ]] || die "нет шаблона ${TEMPLATE}"

# --- обнаружение чужого Caddy (наш собственный стек не считаем) -----------
EXISTING="none"
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet caddy 2>/dev/null; then
    EXISTING="systemd"
fi
FOREIGN_CONTAINER=""
if [[ "${EXISTING}" == "none" ]] && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    FOREIGN_CONTAINER=$(docker ps \
        --filter "label=com.docker.compose.project!=utilities-caddy" \
        --format '{{.Names}} {{.Image}}' 2>/dev/null \
        | awk 'tolower($2) ~ /caddy/ {print $1; exit}' || true)
    [[ -n "${FOREIGN_CONTAINER}" ]] && EXISTING="docker"
fi
OUR_CADDY=$(docker ps --filter "label=com.docker.compose.project=utilities-caddy" \
    --format '{{.Names}}' 2>/dev/null | head -1 || true)

# --- выбор режима ----------------------------------------------------------
REQUESTED="${MODE_FLAG:-${CADDY_MODE:-auto}}"
case "${REQUESTED}" in
    auto)     [[ "${EXISTING}" == "none" ]] && MODE="docker" || MODE="external" ;;
    external|docker) MODE="${REQUESTED}" ;;
    *) die "CADDY_MODE должен быть auto|external|docker, а не «${REQUESTED}»" ;;
esac
if [[ "${PRINT_MODE}" == "1" ]]; then
    echo "${MODE}"
    exit 0
fi

generate() {
    local mode="$1" upstream_host upstream_prefix global out header
    if [[ "${mode}" == "docker" ]]; then
        upstream_prefix=""
        out="generated/Caddyfile"
        header="# Полный Caddyfile для стека utilities-caddy (своего Caddy).
# Сгенерирован scripts/caddy-config.sh из caddy/utilities.caddy.tmpl и .env.
# Руками не правим: меняешь .env и перегенерируешь."
        if [[ -n "${ACME_EMAIL}" ]]; then
            global=$'{\n\temail '"${ACME_EMAIL}"$'\n}'
        else
            global=""
        fi
        UP_AGENT="kwork-agent:8099"
        UP_KUMA="uptime-kuma:3001"
        UP_DOZZLE="dozzle:8080"
        UP_BARK="bark-server:8080"
        UP_LANDING="landing:80"
    else
        upstream_host="${UPSTREAM_HOST}"
        out="generated/utilities.caddy"
        header="# Фрагмент Caddyfile для УЖЕ существующего Caddy на сервере.
# Подключение (одна строка, один раз):
#   import /etc/caddy/conf.d/utilities.caddy"
        global=""
        UP_AGENT="${upstream_host}:${AGENT_PORT:-18099}"
        UP_KUMA="${upstream_host}:${KUMA_PORT:-13001}"
        UP_DOZZLE="${upstream_host}:${DOZZLE_PORT:-18080}"
        UP_BARK="${upstream_host}:${BARK_PORT:-18081}"
        UP_LANDING="${upstream_host}:${LANDING_PORT:-18082}"
    fi

    mkdir -p generated
    say "генерация ${out} (режим ${mode})"
    python3 - "${TEMPLATE}" "${out}" "${header}" "${global}" \
        "${UP_AGENT}" "${UP_KUMA}" "${UP_DOZZLE}" "${UP_BARK}" "${UP_LANDING}" <<'PY'
import sys

template_path, out_path, header, global_block = sys.argv[1:5]
up_agent, up_kuma, up_dozzle, up_bark, up_landing = sys.argv[5:10]
text = open(template_path, encoding="utf-8").read()
mapping = {
    "{{GLOBAL}}": global_block,
    "{{DOMAIN}}": __import__("os").environ["DOMAIN"],
    "{{AUTH_USER}}": __import__("os").environ["BASIC_AUTH_USER"],
    "{{AUTH_HASH}}": __import__("os").environ["BASIC_AUTH_HASH"],
    "{{AUTH_DIRECTIVE}}": __import__("os").environ.get("CADDY_AUTH_DIRECTIVE", "basic_auth"),
    "{{UPSTREAM_AGENT}}": up_agent,
    "{{UPSTREAM_KUMA}}": up_kuma,
    "{{UPSTREAM_DOZZLE}}": up_dozzle,
    "{{UPSTREAM_BARK}}": up_bark,
    "{{UPSTREAM_LANDING}}": up_landing,
}
for key, value in mapping.items():
    text = text.replace(key, value)
open(out_path, "w", encoding="utf-8").write(header + "\n\n" + text.lstrip("\n"))
print(f"  upstream'ы: {up_agent}, {up_kuma}, {up_dozzle}, {up_bark}, {up_landing}")
PY
    echo "${out}"
}

validate() {
    local file="$1"
    if command -v caddy >/dev/null 2>&1; then
        caddy validate --config "${file}" --adapter caddyfile >/dev/null 2>&1 \
            && echo "  caddy validate: OK" \
            || { caddy validate --config "${file}" --adapter caddyfile; die "валидация не прошла"; }
    elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        docker run --rm -v "${PWD}/generated:/cfg:ro" caddy:2.8-alpine \
            caddy validate --config "/cfg/$(basename "${file}")" --adapter caddyfile >/dev/null 2>&1 \
            && echo "  caddy validate (docker): OK" \
            || echo "  ! проверить не удалось — проверь на сервере"
    else
        echo "  ! ни caddy, ни docker недоступны — синтаксис не проверен"
    fi
}

confirm() {
    [[ "${ASSUME_YES}" == "1" ]] && return 0
    read -r -p "$1 [y/N] " answer
    [[ "${answer}" == "y" || "${answer}" == "Y" ]]
}

print_dns() {
    cat <<EOF

A-записи (все на IP этого сервера):
  ${DOMAIN}
  kwork.${DOMAIN}
  kuma.${DOMAIN}
  bark.${DOMAIN}
  logs.${DOMAIN}
Проверка: curl -fsSI https://kwork.${DOMAIN}   (401 без пароля = auth работает)
EOF
}

# --- внешний Caddy ---------------------------------------------------------
install_external() {
    local out="$1"
    case "${EXISTING}" in
        systemd)
            say "подключение к системному Caddy"
            confirm "Записать в /etc/caddy/conf.d и перезагрузить Caddy?" || die "отменено"
            sudo mkdir -p /etc/caddy/conf.d
            sudo cp "${out}" /etc/caddy/conf.d/utilities.caddy
            local main=/etc/caddy/Caddyfile
            [[ -f "${main}" ]] || die "не найден ${main}"
            if ! grep -q "conf.d/utilities.caddy" "${main}"; then
                sudo cp "${main}" "${main}.bak.$(date +%Y%m%d-%H%M%S)"
                printf '\n# utilities-stack\nimport /etc/caddy/conf.d/utilities.caddy\n' \
                    | sudo tee -a "${main}" >/dev/null
                echo "  импорт добавлен (бэкап рядом)"
            else
                echo "  импорт уже есть"
            fi
            if ! sudo caddy validate --config "${main}" --adapter caddyfile >/dev/null; then
                local backup
                backup=$(ls -1t "${main}".bak.* 2>/dev/null | head -1)
                [[ -n "${backup}" ]] && sudo cp "${backup}" "${main}" && echo "  ! откатил конфиг из ${backup}"
                die "валидация не прошла"
            fi
            sudo systemctl reload caddy
            echo "  Caddy перезагружен"
            ;;
        docker)
            say "подключение к чужому Caddy-контейнеру ${FOREIGN_CONTAINER}"
            local mount host_cfg container_cfg host_dir container_dir
            mount=$(docker inspect "${FOREIGN_CONTAINER}" \
                --format '{{range .Mounts}}{{.Source}}=>{{.Destination}} {{end}}' \
                | tr ' ' '\n' | grep -E '/Caddyfile(=>|$)' | head -1)
            [[ -n "${mount}" ]] || die "не нашёл смонтированный Caddyfile — сделай вручную"
            host_cfg="${mount%%=>*}"; container_cfg="${mount##*=>}"
            host_dir="$(dirname "${host_cfg}")"; container_dir="$(dirname "${container_cfg}")"
            confirm "Положить рядом ${host_cfg} и перезагрузить контейнер?" || die "отменено"
            cp "${out}" "${host_dir}/utilities.caddy"
            if ! grep -q "utilities.caddy" "${host_cfg}"; then
                cp "${host_cfg}" "${host_cfg}.bak.$(date +%Y%m%d-%H%M%S)"
                printf '\n# utilities-stack\nimport %s/utilities.caddy\n' "${container_dir}" >>"${host_cfg}"
            fi
            docker exec "${FOREIGN_CONTAINER}" caddy validate \
                --config "${container_cfg}" --adapter caddyfile >/dev/null \
                || die "валидация не прошла — правь ${host_cfg} вручную"
            docker exec "${FOREIGN_CONTAINER}" caddy reload --config "${container_cfg}"
            echo "  Caddy в контейнере перезагружен"
            ;;
        *)
            echo "  ! локального Caddy нет: файл ${out} сгенерирован," >&2
            echo "    скопируй его на сервер, где Caddy работает, и добавь import" >&2
            ;;
    esac
}

# --- свой Caddy ------------------------------------------------------------
install_docker() {
    local out="$1"
    say "запуск стека caddy"
    bash "${PWD}/scripts/stack.sh" caddy update
    sleep 2
    if docker exec caddy wget -qO- http://127.0.0.1:2019/config/ >/dev/null 2>&1; then
        echo "  admin API Caddy отвечает"
    else
        echo "  ! admin API не ответил. Логи:" >&2
        docker logs --tail=40 caddy >&2 || true
        die "Caddy не поднялся"
    fi
    echo "  конфиг: ${out} (перечитывается перезапуском стека)"
}

# --- выполнение ------------------------------------------------------------
OUT=$(generate "${MODE}" | tail -1)
say "проверка синтаксиса"
validate "${OUT}"

cat <<EOF

Режим:            ${MODE}
Найденный Caddy:  ${EXISTING}
Файл:             ${OUT}
EOF

if [[ "${INSTALL}" != "1" ]]; then
    case "${MODE}" in
        external)
            cat <<EOF

Подключение вручную (безопасный путь):
  1) sudo mkdir -p /etc/caddy/conf.d
  2) sudo cp ${OUT} /etc/caddy/conf.d/utilities.caddy
  3) в /etc/caddy/Caddyfile добавь: import /etc/caddy/conf.d/utilities.caddy
  4) sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
     sudo systemctl reload caddy
Автоматически: ./scripts/caddy-config.sh --install
EOF
            ;;
        docker)
            cat <<EOF

Установка:
  ./scripts/caddy-config.sh --mode docker --install
  # это поднимет стек caddy с полным Caddyfile (80/443 должны быть свободны)
EOF
            ;;
    esac
    print_dns
    exit 0
fi

if [[ "${MODE}" == "docker" ]]; then
    install_docker "${OUT}"
else
    install_external "${OUT}"
fi

if [[ -n "${OUR_CADDY}" && "${MODE}" == "external" ]]; then
    echo "  ! замечание: наш стек caddy тоже запущен (${OUR_CADDY}) — возможно, конфликт за 80/443"
fi

print_dns

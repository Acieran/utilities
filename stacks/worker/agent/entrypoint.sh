#!/usr/bin/env bash
# Агентский контейнер: только DSH headless, без GitHub-токена и без gh.
# Забирает задания из /jobs/<id>/task.md, пишет result.md/error.log/exit_code
# и метку done. Обёртка (worker) ждёт done и сама делает git/PR.
set -u

JOBS_DIR="${JOBS_DIR:-/jobs}"
TASK_TIMEOUT="${WORKER_TASK_TIMEOUT_SECONDS:-1200}"
DSH_HOME="${DSH_HOME:-/home/agent/.dsh}"
mkdir -p "${DSH_HOME}" 2>/dev/null || true

while true; do
    for dir in "${JOBS_DIR}"/*/; do
        [ -d "${dir}" ] || continue
        [ -f "${dir}/task.md" ] || continue
        [ -f "${dir}/done" ] && continue
        if [ -f "${dir}/cancel" ]; then
            echo 143 > "${dir}/exit_code"
            : > "${dir}/done"
            continue
        fi

        workdir="${dir}repo"
        [ -d "${workdir}" ] || workdir="${dir}"
        cd "${workdir}" || continue

        prompt="$(cat "${dir}/task.md")"
        timeout "${TASK_TIMEOUT}" dsh --profile headless "${prompt}" \
            > "${dir}/result.md" 2> "${dir}/error.log"
        code=$?
        echo "${code}" > "${dir}/exit_code"
        : > "${dir}/done"
        cd / || true
    done
    sleep 2
done

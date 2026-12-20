# RUNBOOK: установка стека на сервер с уже работающим Caddy

Главное отличие от «чистой» установки: **вход (Caddy, 80/443) уже занят** и
принадлежит не нам. Стек не поднимает свой Caddy и не трогает чужие сайты:
он публикует сервисы на `127.0.0.1`, а существующий Caddy проксирует к ним.

```
интернет → Caddy на хосте (уже есть: TLS, домены, чужие сайты)
                ├── kwork.домен ─┐
                ├── kuma.домен  │ reverse_proxy
                ├── logs.домен  ├─→ 127.0.0.1:18099 / 13001 / 18080 / 18081 / 18082
                ├── bark.домен  │
                └── домен ──────┘
стек utilities (отдельный compose-проект, своя сеть, только loopback)
```

## 0. Что нужно заранее

| Что | Требование |
|---|---|
| Caddy | уже установлен **или** его поставим своим стеком (решает `CADDY_MODE=auto`) |
| Домен | A-записи `домен`, `kwork`, `kuma`, `bark`, `logs` → IP сервера |
| Docker | может быть не установлен — поставит `bootstrap.sh` |
| Доступ | пользователь с sudo (для установки сайтов в Caddy) |

## 1. Осмотреться (ничего не меняет)

```bash
git clone <repo-url> ~/utilities && cd ~/utilities
./scripts/preflight.sh
```

В конце будет «вердикт»: какой Caddy найден, свободны ли порты 18099/13001/18080/18081/18082
и какой `UPSTREAM_HOST` ставить. Скрипт только читает.

Четыре возможных сценария:

| Caddy где | `UPSTREAM_HOST` | Особенности |
|---|---|---|
| на этом хосте (systemd) | `127.0.0.1` | ничего дополнительно |
| в контейнере (bridge) | `host.docker.internal` | Caddy нужен `extra_hosts: host.docker.internal:host-gateway` |
| на **другом** сервере | внешний IP этого хоста | порты стека придётся открыть в firewall и проксировать по сети |
| **Caddy нет вообще** | не нужен | `CADDY_MODE=docker`: `deploy.sh` поднимет свой стек caddy (80/443 должны быть свободны) |

## 2. Подготовить хост

```bash
./scripts/bootstrap.sh
```

Скрипт **не ломает чужое**: не трогает Caddy, SSH, UFW, swap, часовой пояс и
запущенные контейнеры. Он только доставляет недостающие утилиты и Docker (если
его нет), проверяет compose plugin и печатает предупреждения о ресурсах.

Проверка: `docker run --rm hello-world`.

## 3. Секреты и настройки

```bash
cp .env.example .env && chmod 600 .env && $EDITOR .env
```

Минимум, что нужно заполнить:

- `DOMAIN` — базовый домен (сервисы будут на поддоменах);
- `UPSTREAM_HOST` — из вердикта `preflight.sh`;
- `BARK_DEVICE_KEY` — пока можно заглушку, заполним в шаге 6;
- `BASIC_AUTH_HASH` — сгенерировать (см. ниже).

Хэш пароля (используй тот Caddy, что уже стоит):

```bash
caddy hash-password --plaintext 'мойпароль'
# или, если caddy в контейнере:
docker exec <caddy> caddy hash-password --plaintext 'мойпароль'
```

**Хэш обязательно в одинарных кавычках.** Он содержит `$` (`$2a$14$…`), а Compose
интерполирует `$` даже в `.env`; без кавычек значение обрежется и все дашборды
будут отдавать 401.

Если Caddy нет — поставь в `.env` `CADDY_MODE=docker` (или оставь `auto`: режим
выберется по факту наличия Caddy) и добавь `ACME_EMAIL`.

Если `caddy version` показывает **< 2.8**, поставь `CADDY_AUTH_DIRECTIVE=basicauth`,
иначе в 2.8+ — `basic_auth` (по умолчанию).

## 3а. Код приложения

`deploy.sh` кладёт код в `stacks/kwork-agent/app` — внутрь каталога стека,
чтобы контекст сборки не выходил за границы compose-проекта (иначе buildx
требует `--allow=fs.read` и сборка падает).

Два способа:

```bash
# 1) из git
echo 'KWORK_AGENT_REPO=https://...' >> .env
# 2) скопировать с машины, где код есть
rsync -a --exclude data --exclude .git ~/kwork-agent/ root@<host>:~/utilities/stacks/kwork-agent/app/
```

Если каталог уже содержит `Dockerfile`, `deploy.sh` его не трогает.

## 4. Поднять стеки

Каждый компонент — отдельный стек. Порядок важен только для Bark: мост
мониторинга ходит в `bark-server` по общей сети.

```bash
./scripts/network.sh              # общая сеть utilities-net (идемпотентно)
./scripts/stack.sh bark up
./scripts/stack.sh kwork-agent up
./scripts/stack.sh monitoring up
./scripts/stack.sh logs up
./scripts/stack.sh landing up
```

Или всё сразу, в правильном порядке:

```bash
./scripts/deploy.sh
```

Скрипт создаёт сеть, обновляет стеки по очереди, проверяет `healthy` у агента и
доступность портов. Все порты — только на `127.0.0.1` (или `BIND_HOST`).

Права на том данных чинятся при `up` стека kwork-agent (UID 10001 внутри).

Проверка без Caddy:

```bash
curl -fsS http://127.0.0.1:18099/api/health
curl -fsS http://127.0.0.1:18081/healthz
```

## 5. Вход: подключить сайты

Скрипт сам понимает, какой сценарий у тебя:

```bash
./scripts/caddy-config.sh --print-mode   # external | docker
./scripts/caddy-config.sh                # сгенерировать и показать инструкции
./scripts/caddy-config.sh --install      # применить
```

**Если Caddy уже есть (`external`)** — генерируется фрагмент и подключается к чужому
конфигу (systemd: `/etc/caddy/conf.d/` + строка `import`; контейнер: файл рядом
с его Caddyfile). Бэкап делается автоматически, при неудачной валидации конфиг
откатывается.

**Если Caddy нет (`docker`)** — генерируется полный `generated/Caddyfile` и
поднимается стек `caddy` (80/443). Внутри контейнера upstream'ы — имена сервисов
(`kwork-agent:8099`), а не `127.0.0.1`. Сертификаты живут в томе `caddy-data`.

Что делает `--install` во внешнем режиме:

- **systemd-Caddy**: кладёт `utilities.caddy` в `/etc/caddy/conf.d/`, один раз
  добавляет в `/etc/caddy/Caddyfile` строку `import /etc/caddy/conf.d/utilities.caddy`
  (с бэкапом `.bak.<дата>`), проверяет `caddy validate` и делает `systemctl reload caddy`;
- **Caddy в контейнере**: находит смонтированный Caddyfile, кладёт фрагмент рядом,
  валидирует и перезагружает через `docker exec … caddy reload`;
- если ничего не нашёл — печатает ручные шаги и выходит.

Ручной путь (если не доверяешь автоматике):

```bash
sudo mkdir -p /etc/caddy/conf.d
sudo cp generated/utilities.caddy /etc/caddy/conf.d/
echo 'import /etc/caddy/conf.d/utilities.caddy' | sudo tee -a /etc/caddy/Caddyfile
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
sudo systemctl reload caddy
```

Фрагмент самодостаточен: определяет свой snippet `utilities_security` (не
конфликтует с чужими), перечисляет пять сайтов и ничего больше не меняет.

Убрать стек из Caddy: удалить `import`-строку и `utilities.caddy`, перезагрузить.

## 5а. Управление компонентами

```bash
./scripts/status.sh                 # что развёрнуто: стеки, контейнеры, health, тома
./scripts/status.sh --ports         # плюс проверка, что каждый порт отвечает

./scripts/stack.sh <name> update    # обновить один компонент
./scripts/stack.sh <name> down      # остановить (тома сохраняются)
./scripts/stack.sh <name> restart
./scripts/stack.sh <name> logs
./scripts/stack.sh <name> ps
./scripts/stack.sh <name> exec python -m kwork_agent status
```

Стеки: `kwork-agent`, `bark`, `monitoring` (Kuma + мост), `logs`, `landing`,
`updates` (watchtower, включается только вручную).

Остановить мониторинг, чтобы не слал алерты, не трогая агента:

```bash
./scripts/stack.sh monitoring down
```

## 6. Свой Bark

Ключ выдаёт **приложение**, а не сервер: сервер хранит пару `device_key ↔ APNs-token`,
а APNs-token приходит от Apple только в приложении. Придуманный ключ не работает.

```bash
./scripts/bark-setup.sh          # статус сервера и ключа + инструкция
./scripts/bark-setup.sh --test   # отправить тестовый пуш
```

Порядок:

1. Приложение Bark на iPhone → Server → `https://bark.<домен>`
   (без домена для проверки: `http://<IP>:18081`).
2. Приложение регистрируется само и показывает `device key`.
3. Ключ в `.env` → `BARK_DEVICE_KEY=<ключ>`.
4. `./scripts/stack.sh kwork-agent update && ./scripts/stack.sh monitoring update`.
5. `./scripts/bark-setup.sh --test` → пуш на телефон.

Если пуш не уходит, а ключ валиден — проверь, что сервер достаёт APNs:
`./scripts/smoke-net.sh`, строка «APNs (iOS-пуши)».

## 7. Мониторинг (Uptime Kuma)

1. `https://kuma.<домен>`, создать администратора.
2. Notifications → Webhook: `http://bark-bridge:8080/hook` (POST, по умолчанию).
3. Мониторы (внутренние имена работают — Kuma в той же сети):

| Имя | URL | Интервал |
|---|---|---|
| kwork-agent alive | `http://kwork-agent:8099/api/health` | 60 с |
| kwork-agent ready | `http://kwork-agent:8099/api/ready` | 5 мин — ⚠️ до фикса KW-3 может врать: ready отдаётся и после упавшего скана |
| bark-server | `http://bark-server:8080/healthz` | 60 с |
| дашборд снаружи | `https://kwork.<домен>` + Basic Auth | 5 мин |

4. Проверка алерта: `docker stop kwork-agent` → пуш «🔴 DOWN» ≤ 2 мин;
   `docker start kwork-agent` → «🟢 UP».

**Алерты внутри агента.** Kuma ловит смерть процесса, но не тихие отказы: скан
упал с 429, выдача опустела, цикл завис. Для этого у агента свой контур
(`docs/OPERATIONS.md` §6 в репозитории kwork-agent):

| Алерт | Когда |
|---|---|
| `scan_error` | `last_error` непустой |
| `scan_stale` | последний скан старше 45 мин |
| `no_new_orders` | новых заказов нет 72 ч |

Проверка: `docker exec kwork-agent python -m kwork_agent alerts --dry-run`
(показать) и `--force` (отправить тестовый пуш). Настройки — `[alerts]` в
`stacks/kwork-agent/config/config.toml`.

### Обновление Uptime Kuma v1 → v2

Тег `1` больше не поддерживается: нет исправлений ошибок и безопасности. Переход
на `2` — мажорный, с миграцией базы, которая переписывает таблицу heartbeat.
По данным автора: 20 мониторов и 90 дней истории — около 7 минут; больше данных
или слабее диск — часы. **Прерывать нельзя**: при обрыве остаётся только откат из бэкапа.

```bash
./scripts/backup-kuma.sh --keep-stopped   # стоп + архив тома kuma-data
./scripts/backup-kuma.sh                  # (если нужен ещё и обычный бэкап со стартом)
./scripts/stack.sh monitoring update      # поднимет v2 и запустит миграцию
docker logs -f uptime-kuma                # следить до конца миграции
```

Сделай **две** копии архива в разные места: миграция необратима.

Что меняется в v2 (важное для нас):

- «Backup/Restore из JSON» удалён — бэкап только копией каталога `data`;
- форматы `:duration` в badge-эндпоинтах ограничены (`24`, `24h`, `30d`, `1y`);
- у новых мониторов retries по умолчанию `0`, у существующих значение сохраняется;
- шаблоны SMTP-уведомлений перешли на LiquidJS (регистр переменных важен). Мы
  используем webhook, так что нас это не задевает.

Откат: восстановить том из архива и вернуть `image: louislam/uptime-kuma:1`,
затем `./scripts/stack.sh monitoring update`. Команды восстановления скрипт
печатает после `--keep-stopped`.

Если хочется меньше образа — есть `2-slim`, но `2` рекомендуют сами авторы.

### Единый логин вместо двойного

По умолчанию получается два замка: Caddy спрашивает basic auth, потом Kuma и
Dozzle — свои логины. Это можно свести к одному.

**Kuma:** Settings → Security → **Disable Authentication**. Kuma перестаёт
спрашивать пароль, вход остаётся только через basic auth Caddy.

**Dozzle:** уже настроен на `DOZZLE_AUTH_MODE=forward` — Caddy передаёт имя
пользователя в заголовке `Remote-User`, Dozzle его доверяет и не показывает свой
логин. Отдельный `users.yml` при этом не нужен.

Важно про безопасность: в forward-режиме Dozzle верит заголовку, поэтому порт
`18080` нельзя открывать наружу — только `127.0.0.1` и Caddy. У Dozzle есть
доступ к docker.sock, то есть это фактически root на хосте; единственный замок —
basic auth Caddy, и пароль должен быть сильным.

Если хочется отдельный логин Dozzle (например, чтобы дать кому-то только логи):

```bash
# .env: DOZZLE_AUTH_MODE=simple
./scripts/dozzle-auth.sh
./scripts/stack.sh logs update
```

### Мониторы и алерты: только руками

У Uptime Kuma нет поддерживаемого API для создания мониторов: официальный путь —
веб-интерфейс. Пять мониторов (см. таблицу в §7) заводятся один раз за ~5 минут.

Автоматизировать можно не создание, а **перенос**: `./scripts/backup-kuma.sh`
снимает том `kuma-data`, и на новом сервере конфигурация восстанавливается из
архива вместо повторной настройки. Это же — единственный поддерживаемый бэкап
после перехода на v2 (JSON-экспорт удалён).

Если когда-нибудь понадобится «мониторы как код», это уже другой инструмент:
Gatus читает YAML-конфиг из git. Для Kuma есть только неофициальные библиотеки,
которые ломаются при обновлениях — в прод такое не берём.

## 7а. Dozzle: логи

Dozzle показывает логи всех контейнеров, поэтому без аутентификации его нельзя
держать даже за Caddy: предупреждение «Anyone who can reach Dozzle can read your
logs» появляется именно из-за этого.

**По умолчанию (`DOZZLE_AUTH_MODE=forward`)** отдельного логина Dozzle нет:
Caddy проверяет basic auth и передаёт имя пользователя в заголовке `Remote-User`,
Dozzle ему доверяет. Один пароль на всё, `users.yml` не нужен.

**Если нужен отдельный логин Dozzle** (например, дать кому-то только логи):

```bash
# .env: DOZZLE_AUTH_MODE=simple
./scripts/dozzle-auth.sh                    # спросит пароль, создаст admin
./scripts/dozzle-auth.sh --user ops --email ops@example.ru --name "Ops"
./scripts/stack.sh logs update
```

Скрипт генерирует `generated/dozzle-users.yml` (bcrypt, права 600) и
перезапускает стек. Настройки и сессии живут в томе `dozzle-data` — без него
логин слетал бы при каждом пересоздании контейнера. В simple-режиме `deploy.sh`
**пропускает** logs без этого файла: иначе Docker создал бы каталог на месте
`users.yml`.

## 7б. Фоновый воркер задач

Задачи из GitHub Issues выполняются фоновым DSH на VPS: research, разбор
бизнес-плана, тексты и (после включения) код — ветка + PR. Браузерные задачи
(маркетплейсы, капчи) остаются в `queue:manual` и делаются на домашнем полном DSH.

Устройство: `worker` (Python-обёртка, GitHub-токен) и `worker-agent` (DSH
headless, ключ модели) в одном стеке `stacks/worker`, общий том `/jobs`. У агента
нет GitHub-токена, `gh` и доступа к `utilities-net` — только файлы задания.

Диалог: один issue = один DSH-сеанс. Первый запуск создаёт сеанс через
`dsh --profile headless --json` (session id сохраняется в state), следующие ходы
идут с `--session-id` из стабильного workspace `/jobs/sessions/<issue>/workspace`.
После ответа достаточно написать комментарий в issue — при `WORKER_AUTO_CONTINUE=1`
воркер сам продолжит диалог (метки `queue:done`/`queue:blocked` не требуют
перевыставления); ручной `queue:ready` тоже продолжает тот же сеанс. Внутри
issue ответы публикуются комментариями; у комментариев бота скрытый маркер,
поэтому они не запускают новый ход.
Версия DSH закреплена в `stacks/worker/agent/Dockerfile` (`0.3.0-rc.4`); ей нужен
Node `^24.22.3`, поэтому образ на `node:24-bookworm-slim`, а `/tmp` у агента
смонтирован с `exec` (DSH кладёт туда нативный addon).

### GitHub-подготовка (один раз)

1. Приватный репозиторий `Acieran/labs`.
2. Метки: `queue:ready`, `queue:manual`, `queue:wip`, `queue:done`,
   `queue:blocked`, `type:research`, `type:plan`, `type:code`,
   `needs:browser`, `needs:info`.
3. Issue-шаблон: скопировать `stacks/worker/ISSUE_TEMPLATE.md` в
   `.github/ISSUE_TEMPLATE/task.md` репозитория.
4. Защита `main`: PR обязателен, force-push запрещён, bypass-list пуст
   (убедиться, что токен не может пушить в `main` напрямую).
5. Fine-grained PAT только на `labs`: Issues RW, Contents RW, Pull requests RW,
   Metadata RO; без Administration/Workflows/создания репозиториев.
   В `.env` → `WORKER_GH_TOKEN=...`.

### Запуск

```bash
./scripts/stack.sh worker update
./scripts/stack.sh worker logs      # worker
# dry-run: что взял бы, ничего не меняя (можно при работающем воркере)
docker exec worker python -u /app/worker.py --once --dry-run
```

Проверка: создать issue с меткой `queue:ready`; в течение пары минут должны
появиться `queue:wip`, комментарий «взял в работу», затем результат и
`queue:done`. Затем написать уточнение комментарием (без меток) — должен
прийти ответ в том же диалоге. Если сессия потеряна, воркер один раз
перезапускает её с новым сеансом и восстанавливает контекст из issue.
Для кода: `type:code` + `WORKER_CODE_ENABLED=1` в `.env`, затем
`./scripts/stack.sh worker update`.

Сессии и workspace лежат в томах `worker-agent-home` и `worker-jobs`; не удаляй
их, если хочешь сохранить историю. Закрытие issue останавливает авто-продолжение.
Каждый ход диалога расходует дневную квоту (`WORKER_MAX_TASKS_PER_DAY`).

### Kuma Push-монитор (dead-man's-switch)

В Uptime Kuma создать монитор типа **Push**, интервал 60 с, grace 5 мин.
URL вида `http://uptime-kuma:3001/api/push/<token>` вписать в
`WORKER_KUMA_PUSH_URL` в `.env` и перезапустить worker. Воркер шлёт heartbeat
раз в 30 с; если упал — Kuma шлёт DOWN через `bark-bridge` → Bark.

### Правила и ограничения

- `WORKER_MAX_TASKS_PER_DAY=6`, `WORKER_TASK_TIMEOUT_SECONDS=1200`, WIP=1;
  авто-продолжение по комментарию включается `WORKER_AUTO_CONTINUE=1` (по
  умолчанию), отключается `0`.
- Кодовые задачи: `WORKER_CODE_ENABLED=0` по умолчанию; включать после проверки
  preflight и пробной задачи.
- Секреты в issue/комментариях блокируются пре-сканом; ответы редактируются.
- Агенту запрещены банковские/клиентские/персональные данные и любые логины,
  покупки, платежи; браузерных инструментов на VPS нет.
- Тяжёлые сборки на сервере не запускать (1 vCPU / 2 ГБ); для них — домашний ПК.

### Если что-то не так

| Симптом | Что смотреть |
|---|---|
| задача вечно в `queue:ready` | `stack.sh worker logs`; токен, лимит квоты, доступ к GitHub API |
| `queue:wip` и тишина | воркер перезапускался: при старте такие задачи уходят в `queue:blocked` |
| `queue:blocked` с причиной | причина в комментарии; написать уточнение или вернуть `queue:ready` (сессия сохраняется) |
| новый комментарий не вызывает ответ | `WORKER_AUTO_CONTINUE=1` в `.env`; issue открыт; метка не `queue:manual`/`needs:browser`; `docker logs worker` |
| диалог сбрасывается | сессия/`worker-agent-home` не удалены? в логах ищи `session ... недоступна` / `новый сеанс` |
| нет heartbeat в Kuma | `WORKER_KUMA_PUSH_URL`, сеть `utilities-net`, логи worker |
| агент не стартует | `docker logs worker-agent`; ключ `DEEPSEEK_API_KEY`, доступ к npm при сборке образа |

## 8. Проверки после установки

```bash
docker compose ps
curl -fsSI https://kwork.<домен>          # 401 без пароля — auth работает
curl -fsS -u admin:пароль https://kwork.<домен>/api/status | jq '.health'
docker compose exec -T kwork-agent python -m kwork_agent doctor
```

Синтаксис Caddy проверяется до применения (`caddy validate` внутри
`caddy-config.sh`), но если правил фрагмент руками:

```bash
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
```

## 9. День второй

| Задача | Команда |
|---|---|
| Обновить код | `./scripts/deploy.sh` |
| Откатить | `git -C stacks/kwork-agent/app checkout <sha> && ./scripts/deploy.sh` |
| Изменить домены/порты | правка `.env` → `./scripts/caddy-config.sh --install` → `./scripts/deploy.sh` |
| Логи | Dozzle `https://logs.<домен>` или `docker compose logs -f kwork-agent` |
| Бэкап | `./scripts/backup.sh` (поставить в cron/таймер) |
| Восстановление | `./scripts/restore.sh backups/<файл>.tar.gz` |
| Автообновление сторонних образов | `docker compose --profile updates up -d` |

## 10. Если что-то не так

| Симптом | Причина | Лечение |
|---|---|---|
| 502 от Caddy | `UPSTREAM_HOST` неверный или стек не поднят | `curl 127.0.0.1:18099/api/health`, поправить `.env`, перегенерировать фрагмент |
| 401 на всех дашбордах | хэш без одинарных кавычек или старая директива | пересоздать хэш, выставить `CADDY_AUTH_DIRECTIVE` по версии |
| Caddy не стартует после установки | конфликт имён snippet-ов или синтаксис | `caddy validate` покажет; откатить бэкап `Caddyfile.bak.*` |
| порт 18099 занят | чужой сервис слушает loopback | сменить `AGENT_PORT` и перегенерировать Caddy |
| `caddy` в docker-режиме падает с `address already in use` | 80/443 заняты другим процессом | остановить чужой Caddy или перейти в `CADDY_MODE=external` |
| `Permission denied` на `./scripts/stack.sh` | при клоне/распаковке потерян бит исполнения | `chmod +x scripts/*.sh` (или `git pull` — в репозитории режимы исправлены) |
| «404» на поддомене | DNS ещё не разошёлся | `dig kwork.<домен>` |
| Сертификат от staging в браузере / `ca=acme-staging` в логах | остался `acme_ca` в конфиге или закэшированный staging-сертификат в томе | `docker exec caddy grep -n acme_ca /etc/caddy/Caddyfile`; если пусто — смотреть `docker logs --since`, не старые ли это строки; для сброса: `docker exec caddy rm -rf /data/caddy/certificates/acme-staging-v02.api.letsencrypt.org-directory && docker restart caddy` |
| В логах Caddy `aborting with incomplete response` на `/api/containers/logs/stream` | клиент закрыл SSE (ушёл со страницы, обновил) — Caddy логирует это как error | норма, если логи в браузере идут; если нет — проверить, что нет `encode` для сайта, `docker logs dozzle`, и попробовать без HTTP/3 |
| TLS не выпускается: `tls: no application protocol` | на 443 отвечает не Caddy (панель, Cloudflare-прокси, чужой nginx, не тот IP) | `./scripts/diag-tls.sh <домен>`: сверить A-запись с публичным IP и ALPN `acme-tls/1` |
| пуши не доходят, Kuma «UP» | стек bark не поднят или сеть не общая | `./scripts/stack.sh bark up`, `./scripts/network.sh`, затем `./scripts/stack.sh monitoring restart` |
| Kwork отдаёт 403 | IP датацентра | прокси либо скан с домашней машины |
| удалённый Caddy получает connection refused | `BIND_HOST=127.0.0.1` при Caddy на другом хосте | задать приватный IP в `BIND_HOST` и перезапустить стек |

## 11. Если Caddy на другом сервере

По умолчанию порты стека слушают `127.0.0.1`, поэтому удалённый Caddy до них не
достучится. Нужно решить, как соединить два хоста — варианты по возрастанию риска:

**A. Приватная сеть (рекомендую).** WireGuard или Tailscale между серверами,
затем стек слушает приватный адрес:

```bash
# .env на сервере со стеком
BIND_HOST=10.8.0.2            # приватный IP этого хоста в туннеле
UPSTREAM_HOST=10.8.0.2        # этот же адрес подставится в фрагмент
```

```bash
docker compose up -d
./scripts/caddy-config.sh     # сгенерировать фрагмент для Caddy-сервера
```

**B. Публичный IP + firewall.** `BIND_HOST=0.0.0.0`, но тогда обязательно
ограничить доступ только IP Caddy-сервера:

```bash
sudo ufw allow from <IP caddy-сервера> to any port 18099 proto tcp
# и остальные: 13001, 18080, 18081, 18082
```

**C. SSH-туннель.** Оставить `BIND_HOST=127.0.0.1` и пробросить порты с
Caddy-сервера (`ssh -N -L 18099:127.0.0.1:18099 stack-host`), в фрагменте —
`UPSTREAM_HOST=127.0.0.1`. Трафик шифруется, но туннель надо держать живым.

В любом варианте фрагмент генерируется на сервере со стеком и переносится на
Caddy-сервер; между `reverse_proxy` и бэкендом трафик идёт по HTTP, поэтому
вариант без туннеля допустим только внутри приватной сети.

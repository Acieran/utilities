# utilities — платформа для моих утилит

Вход поддерживает **два сценария**, и выбирается он сам:

- **Caddy уже есть** — ничего не отбираем, добавляем в него один фрагмент с нашими
  доменами; сервисы слушают `127.0.0.1`.
- **Caddy нет** — поднимаем свой стек `stacks/caddy`, он держит 80/443 и проксирует
  к остальным стекам по общей сети.

Каждый компонент разворачивается **отдельным стеком**.

Первая утилита — `kwork-agent` (поиск заказов Kwork + черновики откликов; сейчас
тестовый режим — шаблонные, LLM выключена).

## Компоненты как отдельные стеки

```
stacks/
├── caddy/        compose.yaml   свой Caddy (только если его нет)  80/443
├── kwork-agent/  compose.yaml   kwork-agent:local  :18099   volume kwork-data
├── bark/         compose.yaml   bark-server        :18081   volume bark-data
├── monitoring/   compose.yaml   uptime-kuma        :13001   volume kuma-data
│                                bark-bridge
├── logs/         compose.yaml   dozzle             :18080
├── landing/      compose.yaml   nginx (страница)   :18082
└── updates/      compose.yaml   watchtower (опционально, вручную)
```

Почему так: падение мониторинга не роняет агента, обновление Bark не требует
перезапуска приложения, а остановить одну утилиту можно, не трогая остальные.
Цена — общая сеть и порядок запуска (см. ниже).

```
Caddy на хосте (уже есть, 80/443, TLS)
   └─ reverse_proxy → 127.0.0.1:18099/13001/18080/18081/18082

общая docker-сеть utilities-net:
   kwork-agent ──→ bark-server:8080/push
   uptime-kuma ──→ bark-bridge ──→ bark-server ──→ APNs → iPhone
```

## Что тут есть

```
stacks/*/compose.yaml        по одному независимому стеку на компонент
caddy/utilities.caddy.tmpl   шаблон фрагмента для СУЩЕСТВУЮЩЕГО Caddy
generated/                   сгенерированный фрагмент (в git не попадает)
.env.example                 секреты, порты, домен (→ .env, chmod 600)
sites/index.html             лендинг со ссылками на сервисы
stacks/kwork-agent/app/      код приложения (не в git: приносит deploy.sh)
stacks/monitoring/bark-bridge/  webhook Uptime Kuma → Bark (stdlib, 13 тестов)
stacks/worker/               фоновый воркер задач: GitHub Issues → DSH headless → результат
scripts/                     network, stack, status, deploy, caddy-config,
                             preflight, bootstrap, smoke-net, diag-tls,
                             dozzle-auth, bark-setup, backup, backup-kuma, restore
tests/                       юнит-тесты воркера (python3 -m unittest discover -s tests)
docs/                        RUNBOOK, PLAN, SIZING, DR, BACKLOG, DEFINITION
```

## Быстрый старт

```bash
./scripts/preflight.sh            # только чтение: что занято, какой Caddy
./scripts/bootstrap.sh            # docker и утилиты, чужое не трогает
cp .env.example .env && chmod 600 .env && $EDITOR .env

# код приложения: KWORK_AGENT_REPO=<git-url> в .env либо
#   rsync -a --exclude data --exclude .git ~/kwork-agent/ <host>:~/utilities/stacks/kwork-agent/app/
./scripts/network.sh              # общая сеть utilities-net
./scripts/stack.sh bark up        # сначала Bark
./scripts/stack.sh kwork-agent up
./scripts/stack.sh monitoring up  # Kuma + мост
./scripts/stack.sh logs up
./scripts/stack.sh landing up
# или всё сразу: ./scripts/deploy.sh

# вход: если Caddy есть — фрагмент, если нет — свой стек (решает CADDY_MODE=auto)
./scripts/caddy-config.sh --install
```

## Управление одним стеком и обзор

```bash
./scripts/stack.sh <name> update    # собрать/потянуть и поднять
./scripts/stack.sh <name> down      # остановить и убрать (тома остаются)
./scripts/stack.sh <name> logs
./scripts/stack.sh <name> ps
./scripts/stack.sh <name> exec python -m kwork_agent status

./scripts/status.sh                 # что развёрнуто: стеки, контейнеры, health, тома
./scripts/status.sh --ports         # плюс проверка доступности по портам
```

Стеки: `kwork-agent`, `bark`, `monitoring` (`uptime-kuma` + `bark-bridge`),
`logs` (`dozzle`), `landing`, `updates` (только по требованию).

## Правила

1. **Вход — один из двух.** Либо чужой Caddy получает ровно один `import`
   самодостаточного фрагмента, либо поднимается наш `stacks/caddy` с полным
   Caddyfile. Одновременно — никогда: 80/443 принадлежат одному владельцу.
2. **Один компонент — один compose-проект.** Имя проекта `utilities-<stack>`,
   общая сеть `utilities-net` создаётся `network.sh`.
3. Имена контейнеров и томов фиксированы (`kwork-agent`, `kwork-data`), чтобы
   скрипты бэкапа/восстановления не зависели от того, каким стеком что поднято.
4. Порты слушают `127.0.0.1` (меняется `BIND_HOST` для удалённого Caddy).
5. Состояние в томах, конфиг в git, секреты в `.env`.
6. Свой код обновляется только `stack.sh update`; чужие образы — по желанию
   через `updates` (watchtower с меткой).

## Проверки

```bash
for s in bark kwork-agent monitoring logs landing updates; do
  docker compose --project-name "utilities-$s" --env-file .env \
    -f "stacks/$s/compose.yaml" config -q || echo "FAIL $s"
done
./scripts/smoke-net.sh                                  # доступны ли Kwork/Docker Hub/APNs
./scripts/diag-tls.sh kwork.<домен>                    # почему не выпускается сертификат
./scripts/acceptance.sh                                # приёмка: «мы закончили?»
./scripts/caddy-config.sh                               # генерация + caddy validate (оба режима)
./scripts/caddy-config.sh --print-mode                  # какой режим выбран: external|docker
python3 -m unittest discover -s stacks/monitoring/bark-bridge    # тесты моста
./scripts/backup.sh                                     # бэкап + проверка архива
```

## Документация

| Документ | О чём |
|---|---|
| [PLAN.md](docs/PLAN.md) | архитектура, выбор инструментов, этапы и статус |
| [RUNBOOK.md](docs/RUNBOOK.md) | установка на сервер с существующим Caddy |
| [SIZING.md](docs/SIZING.md) | замеры, требования к железу, соседство с чужими проектами |
| [DR.md](docs/DR.md) | восстановление платформы и проверка бэкапов |
| [BACKLOG.md](docs/BACKLOG.md) | что чинить: приоритеты и приёмка |
| [DEFINITION.md](docs/DEFINITION.md) | DoR/DoD: когда пункт готов к работе и когда контур закончен |

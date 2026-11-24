# utilities — платформа для моих утилит

Стек для сервера, где **уже есть Caddy**: он держит 80/443 и обслуживает другие
сайты, а мы лишь добавляем ему один фрагмент с нашими доменами. Утилиты живут
отдельным compose-проектом и слушают только `127.0.0.1`.

Первая утилита — `kwork-agent` (поиск заказов Kwork + черновики откликов; сейчас
тестовый режим — шаблонные, LLM выключена), дальше добавляются новые сервисы.

## Что тут есть

```
compose.yaml                 стек: kwork-agent, bark-server, uptime-kuma,
                             bark-bridge, dozzle, landing (+ watchtower по профилю)
caddy/utilities.caddy.tmpl   шаблон фрагмента для СУЩЕСТВУЮЩЕГО Caddy
generated/                   сгенерированный фрагмент (в git не попадает)
.env.example                 секреты, порты, домен (скопировать в .env, chmod 600)
sites/index.html             лендинг со ссылками на сервисы
stacks/kwork-agent/          конфиг и профиль приложения
services/bark-bridge/        webhook Uptime Kuma → Bark (stdlib, 13 тестов)
scripts/                     preflight, bootstrap, deploy, caddy-config,
                             backup, restore
docs/                        RUNBOOK, PLAN, SIZING, DR, BACKLOG
```

## Быстрый старт

```bash
./scripts/preflight.sh            # только чтение: что занято, какой Caddy
./scripts/bootstrap.sh            # docker и утилиты, чужое не трогает
cp .env.example .env && chmod 600 .env && $EDITOR .env
./scripts/deploy.sh               # стек на 127.0.0.1
./scripts/caddy-config.sh         # сгенерировать фрагмент
./scripts/caddy-config.sh --install   # записать в Caddy и перезагрузить
```

Подробно — [docs/RUNBOOK.md](docs/RUNBOOK.md). Почему такие инструменты и сколько
железа — [docs/SIZING.md](docs/SIZING.md). План и решения — [docs/PLAN.md](docs/PLAN.md).
Восстановление — [docs/DR.md](docs/DR.md). Что чинить — [docs/BACKLOG.md](docs/BACKLOG.md).

## Слои и правила

```
интернет → Caddy на хосте (уже есть: TLS, чужие сайты)
             ├── kwork.<домен>  → 127.0.0.1:18099
             ├── kuma.<домен>   → 127.0.0.1:13001
             ├── logs.<домен>   → 127.0.0.1:18080
             ├── bark.<домен>   → 127.0.0.1:18081
             └── <домен>        → 127.0.0.1:18082

внутри стека (сеть stack):
  kwork-agent → bark-server:8080/push
  uptime-kuma → bark-bridge → bark-server → APNs → iPhone
```

1. **Вход не наш.** Стек не поднимает Caddy и не занимает 80/443. В чужой конфиг
   добавляется ровно один `import`; фрагмент самодостаточен.
2. Порты сервисов слушают только loopback — снаружи их не видно.
3. Состояние в томах, конфиг в git, секреты в `.env`.
4. UI наблюдает; управление — git + `deploy.sh`. Поэтому Dozzle с `docker.sock:ro`,
   а не Portainer с полными правами.
5. Свой код обновляется вручную (`deploy.sh`), чужие образы — по желанию через
   watchtower с меткой.

## Проверки

```bash
docker compose config -q                                # валиден ли compose
./scripts/caddy-config.sh                               # генерация + caddy validate
python3 -m unittest discover -s services/bark-bridge    # тесты моста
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

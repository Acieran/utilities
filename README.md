# utilities — платформа для моих утилит

Один VPS, Docker Compose, домен с HTTPS и паролем. Первая утилита — `kwork-agent`
(поиск заказов Kwork + черновики откликов; сейчас в тестовом режиме — шаблонные,
LLM выключена), дальше добавляются новые сервисы.

## Что тут есть

```
compose.yaml              стек: caddy, kwork-agent, bark-server, uptime-kuma,
                          bark-bridge, dozzle (+ watchtower по профилю)
Caddyfile                 TLS, basic auth, маршруты по поддоменам
.env.example              секреты и настройки (скопировать в .env, chmod 600)
sites/index.html          лендинг со ссылками на сервисы
stacks/kwork-agent/       конфиг и профиль конкретно приложения
services/bark-bridge/     webhook Uptime Kuma → Bark (stdlib, 13 тестов)
scripts/                  bootstrap, deploy, backup, restore
docs/                     RUNBOOK (пошагово), SIZING (железо и цены), DR
```

## Быстрый старт

```bash
cp .env.example .env && chmod 600 .env && $EDITOR .env
git clone <kwork-agent-url> services/kwork-agent
./scripts/deploy.sh
```

Подробно — [docs/RUNBOOK.md](docs/RUNBOOK.md). Почему такие инструменты и сколько
нужно железа — [docs/SIZING.md](docs/SIZING.md). Восстановление с нуля —
[docs/DR.md](docs/DR.md).
Бэклог платформы (что чинить) — [docs/BACKLOG.md](docs/BACKLOG.md).

## Слои и правила

```
интернет → Caddy (TLS, basic_auth, маршруты)
             ├── kwork.<домен>  → kwork-agent:8099
             ├── kuma.<домен>   → uptime-kuma:3001
             ├── bark.<домен>   → bark-server:8080
             ├── logs.<домен>   → dozzle:8080
             └── <домен>        → статический лендинг

kwork-agent → bark-server:8080/push (внутренняя сеть)
uptime-kuma → bark-bridge:8080/hook → bark-server → APNs → iPhone
```

1. Снаружи виден только Caddy — порты сервисов не публикуются.
2. Состояние в томах, конфиг в git, секреты в `.env` (в git не попадают).
3. UI наблюдает; управление — git + `deploy.sh`. Поэтому Dozzle с `docker.sock:ro`,
   а не Portainer с полными правами.
4. Свой код обновляется только вручную (`deploy.sh`), чужие образы — по желанию
   через watchtower с меткой.

## Документация

| Документ | О чём |
|---|---|
| [PLAN.md](docs/PLAN.md) | план платформы: архитектура, выбор инструментов, этапы и статус |
| [RUNBOOK.md](docs/RUNBOOK.md) | от пустого VPS до рабочего стека, шаг за шагом |
| [SIZING.md](docs/SIZING.md) | замеры, требования к железу, цены, когда масштабироваться |
| [DR.md](docs/DR.md) | восстановление платформы и проверка бэкапов |
| [BACKLOG.md](docs/BACKLOG.md) | что чинить: приоритеты и приёмка |

## Проверки

```bash
docker compose config                                   # валиден ли compose
docker compose exec caddy caddy validate \
  --config /etc/caddy/Caddyfile --adapter caddyfile     # валиден ли Caddyfile
python3 -m unittest discover -s services/bark-bridge    # тесты моста
./scripts/backup.sh                                     # бэкап + проверка архива
```

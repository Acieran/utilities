# RUNBOOK: от пустого VPS до рабочего стека

Документ рассчитан на то, чтобы через полгода ты (или другой человек) поднял всё
с нуля, не вспоминая детали. Порядок шагов важен: DNS до Caddy, `.env` до `up`.

## 0. Предпосылки

| Что | Требование |
|---|---|
| VPS | Ubuntu 22.04/24.04, 2 vCPU, 2 ГБ RAM, 40 ГБ, **локация РФ** |
| Домен | A-записи `@`, `kwork`, `kuma`, `bark`, `logs` → IP сервера |
| Доступ | SSH-ключ, root на первом шаге |
| Репозитории | код платформы (этот) и код приложения (`kwork-agent`) |

Проверить DNS до всего остального:

```bash
for h in "" kwork. kuma. bark. logs.; do dig +short "${h}example.ru" ; done
```

Пустой ответ = Caddy не выпустит сертификат и будет ретраить с exponential backoff.

## 1. Базовый слой

```bash
scp scripts/bootstrap.sh root@IP:/root/
ssh root@IP 'DEPLOY_USER=deploy bash /root/bootstrap.sh'
```

Скрипт ставит пакеты, swap, часовой пояс, UFW (22/80/443), fail2ban, Docker из
официального apt-репозитория и пользователя `deploy`. SSH-хардening применяется
**только если** у `deploy` уже есть `authorized_keys` — иначе скрипт предупредит,
чтобы не отрезать доступ.

Проверка: `ssh deploy@IP 'sudo docker run --rm hello-world'`.

## 2. Код и секреты

```bash
ssh deploy@IP
git clone <repo-url> ~/utilities && cd ~/utilities
git clone <kwork-agent-url> services/kwork-agent
cp .env.example .env && chmod 600 .env
```

Сгенерировать basic-auth хэш (на сервере, пароль в историю не попадёт):

```bash
docker run --rm caddy:2.8-alpine caddy hash-password --plaintext 'мойпароль'
```

Вписать в `.env`. **Хэш обязательно в одинарных кавычках**: он содержит `$`
(`$2a$14$...`), а Compose интерполирует `$` даже в `.env`. В одинарных кавычках
значение берётся буквально. Это самая частая ошибка первой установки: без
кавычек Caddy получает обрезанный хэш, все дашборды отдают 401.

## 3. Запуск

```bash
./scripts/deploy.sh
```

Скрипт клонирует/подтягивает код, собирает образ, чинит права на том данных
(UID 10001), поднимает стек и ждёт `healthy`. Если агент не стал healthy —
печатает последние 50 строк лога и выходит с кодом 1.

## 4. Свой Bark

1. На телефоне в приложении Bark: **Server** → `https://bark.example.ru`.
2. Приложение покажет `device_key` — скопировать в `.env` → `BARK_DEVICE_KEY`.
3. Перезапустить агент: `docker compose up -d kwork-agent`.
4. Проверить: `docker compose exec -T kwork-agent python -m kwork_agent notify-test`
   — пуш должен прийти на телефон.

Почему свой: данные и ключи не уходят во внешний сервис, нет зависимости от
`api.day.app`. Остаточный риск открытой регистрации описан в `Caddyfile`.

## 5. Мониторинг (Uptime Kuma)

1. Открыть `https://kuma.example.ru`, создать администратора.
2. **Notifications → Setup Notification → Webhook**:
   `http://bark-bridge:8080/hook` (если задан `HOOK_TOKEN` — `?token=...`),
   метод POST, включить «By default».
3. Добавить мониторы:

| Имя | Тип | URL | Интервал | Ожидание |
|---|---|---|---|---|
| kwork-agent alive | HTTP(s) | `http://kwork-agent:8099/api/health` | 60 с | 200 |
| kwork-agent ready | HTTP(s) | `http://kwork-agent:8099/api/ready` | 5 мин | 200 |
| bark-server | HTTP(s) | `http://bark-server:8080/healthz` | 60 с | 200 |
| dashboard снаружи | HTTP(s) | `https://kwork.example.ru` | 5 мин | 200 + Basic Auth |

Для внешнего монитора в Kuma укажи логин/пароль (настройки монитора →
Authentication). Внутренние имена работают, потому что Kuma в сети `backend`.

4. Проверка алерта: `docker stop kwork-agent` → через ≤2 минут пуш «🔴 DOWN»;
   `docker start kwork-agent` → «🟢 UP».

## 6. Проверки после установки

```bash
docker compose ps                       # все healthy/up
curl -fsSI https://kwork.example.ru     # 401 без пароля (значит, auth работает)
curl -fsS  -u admin:пароль https://kwork.example.ru/api/status | jq '.health'
docker compose exec -T kwork-agent python -m kwork_agent doctor
docker compose exec caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
```

## 7. День второй

**Обновление кода:**

```bash
./scripts/deploy.sh
```

**Откат:** `git -C services/kwork-agent checkout <sha> && ./scripts/deploy.sh`.
Перед обновлением, меняющим схему БД, — бэкап.

**Логи:** `https://logs.example.ru` (Dozzle) или `docker compose logs -f kwork-agent`.

**Бэкап:** `./scripts/backup.sh` (снапшот через `VACUUM INTO` + проверка +
ротация 14 копий + опционально restic). Ставить в cron/systemd-таймер на хосте:

```cron
15 3 * * * cd /home/deploy/utilities && ./scripts/backup.sh >> backups/backup.log 2>&1
```

**Восстановление:** `./scripts/restore.sh backups/<файл>.tar.gz` — сам остановит
агент, восстановит, починит права и поднимет обратно.

**Автообновление сторонних образов** (опционально, своего кода не касается):

```bash
docker compose --profile updates up -d
```

## 8. Если что-то пошло не так

| Симптом | Причина | Лечение |
|---|---|---|
| Caddy не выпускает TLS | DNS ещё не разошёлся / 80 закрыт | `dig`, `docker compose logs caddy` |
| 401 на всех дашбордах | хэш в `.env` без одинарных кавычек | пересоздать хэш, обернуть в `'...'`, `up -d caddy` |
| `unable to open database file` | том принадлежит root | `docker compose run --rm --user root --entrypoint sh kwork-agent -c 'chown -R 10001:10001 /app/data'` |
| пуши не приходят | `BARK_DEVICE_KEY` пуст или приложение смотрит на старый сервер | `notify-test`, проверить адрес сервера в приложении |
| DOWN, но сервис работает | healthcheck строже реальности | сравнить `/api/health` и `/api/ready` руками |
| Kwork отдаёт 403 | IP датацентра | см. ниже |
| `deploy.sh` падает на health | смотри последние 50 строк лога, он их печатает | обычно битый `config.toml` |

**403 от Kwork:** сначала убедиться, что дело в IP, а не в темпе (`request_delay_seconds`
не меньше 3, `jitter` не 0). Если IP — варианты: резидентный/мобильный прокси,
либо оставить скан на домашней машине и отправлять данные на сервер. Второй путь
не реализован, но архитектура к нему готова: скан и уведомления разделены.

## 9. Что сознательно не сделано

- Нет HA и реплик: один сервер, downtime при перезагрузке — минуты.
- Нет Kubernetes: см. `docs/SIZING.md`, раздел про выбор оркестратора.
- Нет авто-обновления своего кода: миграции БД решает человек.

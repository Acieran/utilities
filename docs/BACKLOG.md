# Бэклог платформы (utilities)

Пункты проверены на текущих файлах. Приоритеты: **P0** — сломает первый же запуск,
**P1** — риск потери данных или невоспроизводимый деплой, **P2** — надёжность/удобство,
**P3** — гигиена.

Контекст изменился: вход — существующий Caddy, стек лишь добавляет фрагмент и
слушает loopback. Поэтому часть прежних пунктов про свой Caddy снята.

## Сводка

| ID | P | Тип | Что | Статус |
|---|---|---|---|---|
| PF-1 | P0 | bug | `restic init` не выполняется — первый бэкап падает | открыт |
| PF-2 | P1 | bug | Теги `latest` у bark-server/dozzle/watchtower/nginx | открыт |
| PF-3 | P1 | feature | Нет лимитов ресурсов и read-only rootfs | открыт |
| PF-4 | P1 | feature | Бэкап не автоматизирован (нет таймера) | открыт |
| PF-5 | P2 | feature | `deploy.sh` проверяет compose, но не `.env` | частично |
| PF-6 | P2 | bug | `caddy-config.sh --install` не откатывает конфиг при неудачном validate | открыт |
| PF-7 | P2 | feature | Открытая регистрация Bark | открыт |
| PF-8 | P2 | feature | Автоопределение версии Caddy (basic_auth vs basicauth) | открыт |
| PF-9 | P2 | feature | Нет healthcheck у kuma/dozzle | открыт |
| PF-10 | P3 | docs | Мониторы Kuma настраиваются руками | открыт |
| PF-11 | P3 | feature | Алерт по диску и памяти хоста | открыт |

**Снято:** healthcheck Caddy (не наш сервис), собственный Caddy в compose,
`ACME_EMAIL` (сертификатами владеет хост).

---

## P0

### PF-1 · Первый `restic backup` падает: репозиторий не инициализирован

`scripts/backup.sh` делает `restic backup` и `forget --prune`, но нигде нет
`restic init`. На новом хранилище скрипт упадёт с «repository is not initialized».

**Сделать:**

```bash
docker run --rm -e RESTIC_REPOSITORY -e RESTIC_PASSWORD restic/restic snapshots >/dev/null 2>&1 \
  || docker run --rm -e RESTIC_REPOSITORY -e RESTIC_PASSWORD restic/restic init
```

**Приёмка.** На пустом бакете `./scripts/backup.sh` создаёт репозиторий и снимок.

---

## P1

### PF-2 · Невоспроизводимый деплой из-за `latest`

`finab/bark-server:latest`, `amir20/dozzle:latest`, `containrrr/watchtower:latest`,
`nginx:1.27-alpine` (тег плавающий в пределах минора). Плюс watchtower меняет их
в фоне — состояние сервера перестаёт совпадать с git.

**Сделать.** Закрепить digest (`@sha256:…`), обновлять через `deploy.sh` после
чтения changelog. Watchtower оставить опциональным.

**Приёмка.** `docker compose images` совпадает на двух серверах из одного коммита.

### PF-3 · Нет лимитов ресурсов и read-only rootfs

Контейнер может съесть память соседей по хосту — а хост общий с чужими проектами.

**Сделать.** `mem_limit`, `pids_limit`, `read_only: true` + `tmpfs /tmp` для
`kwork-agent`, `bark-bridge`, `dozzle`, `bark-server`, `landing` (данные в томах).

**Приёмка.** `docker stats` в пределах лимита; контейнер стартует с `read_only`.

### PF-4 · Бэкап не автоматизирован

В RUNBOOK — строка cron для человека, unit-файла в репозитории нет.

**Сделать.** `deploy/kwork-backup.service` + `.timer` (03:15), `install-timers.sh`,
лог в `backups/backup.log`.

**Приёмка.** После ребута `systemctl list-timers` показывает таймер, в логе — снимок.

---

## P2

### PF-5 · `deploy.sh` проверяет compose, но не `.env`

Сделано: `docker compose config -q` перед сборкой. Осталось: `BASIC_AUTH_HASH`
начинается с `$2`, `DOMAIN` без `http://`, порты из `.env` не заняты чужими
процессами (сейчас это знает только `preflight.sh`); предупреждение, если
`BIND_HOST=0.0.0.0` без ограничения по IP.

**Приёмка.** Каждая ошибка — понятное сообщение до сборки образа.

### PF-6 · `--install` не откатывает конфиг при неудачном validate

`caddy-config.sh` делает бэкап `Caddyfile.bak.<дата>`, добавляет `import`, и если
`caddy validate` падает — выходит с ошибкой, **оставляя** сломанный конфиг
(бэкап рядом, но рабочий Caddy может не перезагрузиться сам).

**Сделать.** При ошибке валидации автоматически восстанавливать бэкап и
сообщать «изменения отменены». Отдельно — проверка «фрагмент уже импортирован».

**Приёмка.** Тест с заведомо битым фрагментом: файл вернулся к исходному,
Caddy продолжает работать.

### PF-7 · Открытая регистрация Bark

Маршрут `bark.<домен>` в фрагменте без auth (iOS не умеет basic auth). Любой, кто
знает адрес, может зарегистрировать своё устройство и тратить наши APNs-квоты.

**Сделать:** `--url-prefix` со случайным сегментом; ограничение по IP; mTLS.
Минимум — задокументировать риск и добавить rate-limit на `/register`.

### PF-8 · Версия Caddy определяется вручную

`CADDY_AUTH_DIRECTIVE` надо выставить самому (`basic_auth` для 2.8+,
`basicauth` для старых). `caddy-config.sh` может прочитать `caddy version`
(или `docker exec … caddy version`) и выбрать директиву сам, предупредив, если
версия не распознана.

**Приёмка.** На Caddy 2.7 и 2.8 генерируется соответствующий синтаксис,
`caddy validate` проходит в обоих случаях.

### PF-9 · Нет healthcheck у kuma/dozzle

`uptime-kuma` и `dozzle` без healthcheck: `docker compose ps` показывает `Up`,
даже если процесс завис. У `landing`, `bark-server`, `kwork-agent` проверки есть.

**Сделать.** Добавить проверки или явно записать решение «наблюдаем через Kuma».

---

## P3

### PF-10 · Мониторы Kuma настраиваются руками

Список в RUNBOOK, но нет ни экспорта, ни проверки: при переезде придётся
вспоминать. Нужен `docs/monitors.md` с точными URL/интервалами и, если получится,
seed через API Kuma.

### PF-11 · Нет алерта по диску и памяти хоста

Kuma следит за URL, но не за `df`. Хост общий с чужими проектами — заполнение
диска заденет всех.

**Сделать.** Cron-скрипт `df/free` → webhook `bark-bridge`, либо push-монитор Kuma.

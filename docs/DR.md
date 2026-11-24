# Disaster recovery платформы

Короткая версия: сервер — расходник, состояние — в git (конфиги), в бэкапах
(данные) и в менеджере паролей (секреты). Всё остальное восстанавливается.

## 1. Что где лежит

| Что | Где хранится | Как восстановить |
|---|---|---|
| `stacks/*/compose.yaml`, `caddy/utilities.caddy.tmpl`, конфиги | git (этот репозиторий) | `git clone` |
| фрагмент Caddy на хосте | генерируется из `.env` | `./scripts/caddy-config.sh --install` |
| код приложения | git (репозиторий `kwork-agent`) | `deploy.sh` клонирует |
| секреты (`.env`) | менеджер паролей | скопировать и `chmod 600` |
| база заказов, скоры, черновики | бэкап `.tar.gz` (локально + restic) | `scripts/restore.sh` |
| том Bark (ключи устройств) | restic (том `bark-data`) | перерегистрация в приложении |
| сертификаты TLS | том `caddy-data` | выпустятся заново |
| образ приложения | собирается из git | `docker compose build` |

## 2. Восстановление с нуля

```bash
# 1. новый сервер
ssh root@NEW_IP 'DEPLOY_USER=deploy bash -s' < scripts/bootstrap.sh

# 2. код
ssh deploy@NEW_IP
git clone <repo-url> ~/utilities && cd ~/utilities

# 3. секреты из менеджера паролей
cp .env.example .env && $EDITOR .env && chmod 600 .env

# 4. поднимем пустой стек, чтобы появились тома
./scripts/deploy.sh

# 5. данные
./scripts/restore.sh backups/<последний>.tar.gz

# 6. DNS
# A-записи @, kwork, kuma, bark, logs → NEW_IP, дождаться распространения
```

Порядок важен: сначала стек и тома, потом restore (скрипт останавливает агент,
восстанавливает базу, чинит права и поднимает обратно).

## 3. Проверка после восстановления

```bash
docker compose ps
docker compose exec -T kwork-agent python -m kwork_agent status | head -12
docker compose exec -T kwork-agent sh -c 'tar xzOf /app/data/backups/<файл> manifest.json'
```

Число заказов в `status` должно совпасть с `counts.projects` из манифеста.

## 4. Restore drill (раз в квартал)

```bash
docker volume create drill-kwork
docker run --rm -u root -v drill-kwork:/data -v "$PWD/backups:/backup:ro" \
  alpine:3.20 sh -c 'tar xzf /backup/<файл>.tar.gz -C /data'
docker run --rm -v drill-kwork:/data -p 127.0.0.1:18099:8099 \
  -v "$PWD/stacks/kwork-agent/config/config.toml:/app/config.toml:ro" \
  kwork-agent:local serve --dashboard
curl -fsS localhost:18099/api/status | jq '.db.projects'
docker volume rm drill-kwork
```

Если drill не проходил — бэкапа нет, есть только файлы.

## 5. Частные случаи

**Потерян `.env`:** пересоздать по `.env.example`. Хэш пароля — заново
(`caddy hash-password`), `BARK_DEVICE_KEY` — из приложения Bark, `DEEPSEEK_API_KEY` —
из кабинета провайдера. Данные не страдают.

**Потерян том Bark:** перерегистрировать устройство в приложении, новый ключ
в `.env`, `docker compose up -d kwork-agent bark-bridge`.

**Сменился IP сервера:** обновить DNS, подождать TTL, `docker compose restart caddy`.
Сертификат выпустится заново.

**Сервер скомпрометирован:** не восстанавливать из него. Новый VPS → bootstrap →
`.env` с новыми паролями и новым `device_key` → restore данных → перевыпустить
ключи DeepSeek.

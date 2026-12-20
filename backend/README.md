# Mobile IoT Backend

Backend учебного стенда курса «Мобильные приложения IoT систем».

```
MQTT (Mosquitto) ──▶ ingest-воркер ──▶ TimescaleDB
                            │
REST + JWT ◀── FastAPI ◀────┘──▶ Redis (снимок состояния)
       │
       └──▶ команды / desired-конфигурация ──▶ MQTT ──▶ устройство
```

## Запуск

Отдельно backend не поднимается — он часть стенда:

```bash
cd ../resources
cp .env.example .env          # при необходимости поправьте порты
docker compose up -d --build
./scripts/smoke.sh
```

Миграции выполняет отдельный сервис `migrations` (`alembic upgrade head`) —
это исключает гонку при нескольких инстансах backend.

## Структура

| Путь | Назначение |
|------|-----------|
| `app/main.py` | Сборка приложения, lifespan, подключение роутеров |
| `app/config.py` | Настройки из окружения (`pydantic-settings`) |
| `app/models.py` | Tenant, User, Device, Telemetry (гипертаблица), Command |
| `app/security.py` | bcrypt + JWT (access/refresh) |
| `app/deps.py` | Текущий пользователь, выборка устройства в границах арендатора |
| `app/mqtt.py` | Мост MQTT: ingest пачками + очередь исходящих публикаций |
| `app/cache.py` | Redis: последнее состояние устройства |
| `app/routers/` | `health`, `auth`, `devices` |
| `alembic/` | Схема БД, `create_hypertable` и политика сжатия |

## API

| Метод | Путь | Что делает |
|-------|------|-----------|
| GET | `/healthz`, `/readyz` | Liveness / readiness |
| POST | `/api/v1/auth/login` | Пара токенов по email и паролю |
| POST | `/api/v1/auth/refresh` | Обновление пары |
| GET | `/api/v1/auth/me` | Текущий пользователь |
| GET | `/api/v1/devices` | Список устройств арендатора |
| GET | `/api/v1/devices/{id}` | Карточка устройства |
| GET | `/api/v1/devices/{id}/state` | Последнее состояние (Redis) |
| GET | `/api/v1/devices/{id}/telemetry` | История: `metric`, `from`, `to`, `limit` |
| POST | `/api/v1/devices/{id}/commands` | Команда (`relay`, `reboot`, `identify`) |
| GET | `/api/v1/devices/{id}/commands` | История команд |
| GET | `/api/v1/devices/{id}/commands/{cmd}` | Статус команды |
| GET/PUT | `/api/v1/devices/{id}/config` | Digital twin: desired / reported |

Swagger — `http://localhost:8000/docs`.

## Инженерные решения, на которые стоит обратить внимание

* **Auto-provisioning.** Устройство заводится в БД при первом сообщении из MQTT;
  на реальном стенде этот шаг заменяется claim-процедурой из LAB 10.
* **Пачечная запись.** Точки телеметрии копятся в буфере и пишутся одним
  `INSERT` раз в секунду или каждые 500 точек.
* **Идемпотентность.** Первичный ключ `(device_id, metric, ts)` гасит дубликаты
  QoS 1; `command_id` генерирует клиент, повторный POST не создаёт вторую команду.
* **Защита от BOLA.** Любая выборка устройства ограничена `tenant_id` текущего
  пользователя: чужое устройство неотличимо от несуществующего — одинаковый 404.
* **Публикация через очередь.** HTTP-обработчик кладёт сообщение в `asyncio.Queue`,
  публикует отдельная задача — переподключение к брокеру не ломает запрос API.
* **TTL команд.** Backend проставляет `ts` в момент публикации, устройство само
  отказывается исполнять протухшую команду.

## Что намеренно не сделано (задел для лабораторных)

* Нет per-device ACL и mTLS на брокере — см. `resources/mosquitto/mosquitto.prod.conf`.
* Access-токен не отзывается до истечения TTL — denylist в Redis делается в LAB по security.
* Нет WebSocket/SSE push в мобильный клиент — поверх этого стенда делается отдельно.
* Нет rate limiting и пагинации по курсору.

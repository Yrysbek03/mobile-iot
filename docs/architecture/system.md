# 1. System Architecture

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Система — мониторинг и управление климатическими датчиками (температура, влажность, освещённость, реле)
для нескольких арендаторов (тенантов). Состоит из устройств (симуляторы на Python), MQTT-брокера,
backend на FastAPI, БД PostgreSQL/TimescaleDB, Redis, TLS-прокси Caddy, Firebase Cloud Messaging и
Flutter-приложения для Android. Всё, кроме FCM и телефона, поднимается одной командой `./run.sh stand`
(`docker-compose.yml` + `docker-compose.override.yml`).

## Диаграмма

```mermaid
flowchart LR
  subgraph FIELD["Зона устройств (дом / объект)"]
    D1["Датчики dev-000…004<br/>iot_simulator.py"]
    D2["Устройство в режиме настройки<br/>provisionable_device.py"]
    D3["BLE-периферия<br/>ble_peripheral.py (GATT)"]
  end

  subgraph PHONE["Телефон пользователя (Android)"]
    APP["Flutter-приложение<br/>Riverpod · dio · drift"]
    DB[("SQLite drift<br/>alerts.sqlite: кеш, outbox")]
    KS[("Android Keystore<br/>secure storage: токены")]
    APP --- DB
    APP --- KS
  end

  subgraph STAND["Серверный стенд (Docker Compose, одна машина)"]
    MQ["Mosquitto 2<br/>:1883 логин+ACL · :8883 mTLS · :9001 WS"]
    BE["Backend FastAPI (uvicorn :8000)<br/>REST /api/v1 · WS /ws/telemetry · rule engine · MQTT-мост"]
    CADDY["Caddy :8443<br/>TLS-терминация"]
    PG[("PostgreSQL 16 + TimescaleDB<br/>гипертаблица telemetry, cagg 1m/15m/1h/1d")]
    RD[("Redis 7<br/>последнее состояние, WS fan-out, refresh-сессии")]
    MIG["migrations<br/>alembic upgrade head"]
  end

  FCM["Firebase Cloud Messaging<br/>(Google)"]

  D1 -- "MQTT 3.1.1, QoS 1/0<br/>telemetry, status (retained, LWT)" --> MQ
  MQ -- "commands/req, config/desired" --> D1
  D2 -- "MQTT provisioning/{id}/hello" --> MQ
  APP -- "BLE GATT, AES-256-GCM<br/>Wi-Fi credentials + pop" --> D2
  APP <-- "BLE GATT notify/write<br/>режим «Локально»" --> D3
  MQ <-- "MQTT (user backend), подписка tenants/#" --> BE
  BE -- "SQL asyncpg" --> PG
  BE <-- "RESP: GET/SET, PUB/SUB" --> RD
  MIG -- "DDL" --> PG
  APP -- "HTTPS 1.1, JSON, JWT Bearer<br/>SPKI pinning" --> CADDY
  APP <-- "WSS /ws/telemetry, JSON, подписка по видимости" --> CADDY
  CADDY -- "HTTP / WS (внутри docker-сети)" --> BE
  BE -- "HTTPS, FCM HTTP v1<br/>firebase-admin" --> FCM
  FCM -- "push (data + notification)" --> APP
```

## Компоненты и ответственность

| Компонент | Технология | Отвечает за | Где в коде |
|---|---|---|---|
| Датчики | Python, paho-mqtt | телеметрия раз в 10 с, статус с LWT, исполнение команд, digital twin | `simulator/iot_simulator.py`, `lab_device.py` |
| Устройство для provisioning | Python, BLE через TCP-мост :8767 | приём Wi-Fi по BLE (AES-GCM), выход в MQTT, hello | `simulator/provisionable_device.py` |
| BLE-периферия | Python (TCP-мост :8766 или bleak) | GATT: Environmental Sensing, Battery, команды | `simulator/ble_peripheral.py` |
| Брокер | Eclipse Mosquitto 2 | маршрутизация MQTT, ACL по `%u`/`%c`, mTLS | `mosquitto/mosquitto.conf`, `mosquitto/acl` |
| Backend | FastAPI, SQLAlchemy async, aiomqtt | REST, WS-хаб, ingest телеметрии, команды, provisioning/claim, rule engine, push, sync | `backend/app/` |
| БД | PostgreSQL 16 + TimescaleDB | устройства, пользователи, команды, алерты, телеметрия (гипертаблица) | `backend/alembic/versions/0001…0005` |
| Кеш | Redis 7 | последнее состояние устройства, fan-out WS между инстансами, refresh-сессии | `backend/app/cache.py`, `realtime/ws_hub.py` |
| TLS-прокси | Caddy 2 | HTTPS/WSS :8443 для приложения (как балансировщик в production) | `caddy/Caddyfile`, `certs/api` |
| Push | Firebase Cloud Messaging | доставка уведомлений в 3 состояниях приложения | `backend/app/push.py` |
| Приложение | Flutter 3.32+, Dart 3.8 | UI, офлайн-кеш, outbox, BLE, provisioning, уведомления | `mobile/lib/` (см. `mobile.md`) |

## Протоколы на стрелках

| Откуда → куда | Протокол / порт | Формат | Аутентификация | Частота |
|---|---|---|---|---|
| Датчик → брокер | MQTT 3.1.1 TCP :1883 (в docker-сети), mTLS :8883 | JSON `[{metric,value,unit,ts}]` | логин/пароль или X.509 (CN = device_key) | 1 пакет / 10 с / устройство |
| Брокер ↔ backend | MQTT :1883 | JSON | `backend/backend-pass`, ACL `tenants/#` | весь поток |
| Приложение → backend | HTTPS :8443 → Caddy → HTTP :8000 | JSON, gzip | JWT access 15 мин + refresh 30 дн (ротация) | по действию + sync |
| Приложение ↔ backend live | WSS :8443/ws/telemetry | JSON-события, подписка `{"op":"subscribe","device_ids":[…]}` | токен первым сообщением `{"op":"auth"}` | ≈ 1,5 сообщения/с при 5 устройствах |
| Backend → FCM → приложение | HTTPS (FCM HTTP v1) | data + notification payload | сервисный ключ Firebase (`secrets/`) | по событию rule engine (cooldown 10 мин) |
| Приложение ↔ устройство | BLE GATT (MTU 23…247) | бинарные характеристики / AES-256-GCM-конверт | ключ из `claim_secret` (HKDF), счётчик против replay | по действию |

## Границы развёртывания

| Граница | Что внутри | Как реализовано на стенде | В production |
|---|---|---|---|
| Телефон | приложение, SQLite, Keystore | эмулятор `Pixel_8` (API 36) | телефоны пользователей |
| Docker-сеть `miot_default` | backend, postgres, redis, mosquitto, migrations, simulator | одна машина разработчика | Kubernetes / VM, managed PostgreSQL, Redis |
| Публичный периметр | Caddy :8443, Mosquitto :8883 | порты хоста | балансировщик с TLS, брокер за NLB |
| Внешние сервисы | FCM | проект Firebase `miot-lab-dc1f5k` | тот же, ключ в secret manager |
| Объект пользователя | датчики, BLE | процессы на хосте | ESP32 в доме/теплице |

Порты хоста: API без TLS :8000 (только для разработки и скриптов), HTTPS :8443, MQTT :1884 (переопределено в
`.env`, т. к. 1883 на хосте занят), MQTT mTLS :8883, MQTT-WS :9001, PostgreSQL :5432, Redis :6379.

## Ключевые архитектурные решения

1. **Приложение не подключается к брокеру напрямую** (кроме учебного режима `app mqtt`, Lab 6): live-данные идут
   через backend по WebSocket. Причины: ACL и учётные данные брокера не попадают в APK, подписка по видимости
   и проверка тенанта на сервере, один TLS-канал. ADR-003 в `docs/decisions/tech-selection.md`.
2. **Источник истины — backend** (и устройство для фактического состояния); локальная БД — кеш с курсором
   синхронизации. `docs/architecture/offline-sync.md`.
3. **Мульти-тенантность**: топики `tenants/{tenant}/devices/{device_key}/…`, все запросы REST фильтруются по
   `user.tenant_id` (BOLA проверяется `scripts/security_checks.py`, 25/25).
4. **Миграции — отдельный контейнер** `migrations`, backend стартует только после `service_completed_successfully`
   (нет гонки миграций при нескольких инстансах).
5. **Горизонтальное масштабирование WS** через Redis pub/sub: второй инстанс backend (`./run.sh fanout`)
   доставляет точки, принятые первым (`docs/lab07/fanout.txt`: 10 клиентов, p50 10,5 мс).

Связанные документы: `mobile.md`, `iot.md`, `dfd.md`, `sequences.md`, `database.md`, `mqtt-topics.md`,
`../api/README.md`, `../security/threat-model.md`.

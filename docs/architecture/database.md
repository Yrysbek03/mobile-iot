# 6. Database ER Diagram

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

СУБД — PostgreSQL 16 + TimescaleDB (`timescale/timescaledb:latest-pg16`). Схема — миграции Alembic
`backend/alembic/versions/0001…0005`, модели — `backend/app/models.py`. Миграции применяет отдельный контейнер
`migrations` (`alembic upgrade head`) до старта backend. Локальная БД приложения (drift/SQLite) описана в
конце.

## ER-диаграмма (сервер)

```mermaid
erDiagram
  tenants ||--o{ users : "tenant_id"
  tenants ||--o{ devices : "tenant_id (NULL = не привязано)"
  users ||--o{ devices : "owner_id"
  users ||--o{ push_tokens : "user_id"
  users ||--o{ commands : "issued_by"
  devices ||--o{ telemetry : "device_id"
  devices ||--o{ commands : "device_id"
  devices ||--o{ alerts : "device_id"
  tenants ||--o{ alerts : "tenant_id"

  tenants {
    uuid id PK
    varchar slug UK "t1, t2 — сегмент MQTT-топика"
    varchar name
    timestamptz created_at
  }
  users {
    uuid id PK
    uuid tenant_id FK
    varchar email UK
    varchar password_hash "argon2"
    varchar role "operator / owner"
    bool is_active
    jsonb notification_prefs "отключённые типы, тихие часы"
  }
  devices {
    uuid id PK
    uuid tenant_id FK "NULL до claim"
    varchar device_key "dev-000, p-xxxx, UK вместе с tenant_id"
    varchar name
    varchar state "unclaimed / active"
    bool online
    bool relay
    timestamptz last_seen
    jsonb config_desired
    jsonb config_reported
    varchar claim_secret_hash "SHA-256"
    varchar retired_secret_hash
    timestamptz claim_expires_at
    varchar pop_hash
    timestamptz pop_seen_at
    uuid owner_id FK
    timestamptz updated_at "триггер, курсор /sync"
    timestamptz name_updated_at "LWW имени"
  }
  telemetry {
    uuid device_id PK,FK
    varchar metric PK
    timestamptz ts PK "гипертаблица, чанк 1 сут"
    float value
    varchar unit
  }
  commands {
    uuid command_id PK "генерирует клиент — идемпотентность"
    uuid device_id FK
    uuid issued_by FK
    varchar type
    jsonb params
    int ttl_sec
    varchar status "pending/sent/acked/failed/expired"
    jsonb result
    timestamptz client_ts
    timestamptz queued_at "Lab 12: когда нажали"
    timestamptz expires_at "Lab 12: 410 после"
    timestamptz acked_at
    timestamptz updated_at
  }
  alerts {
    bigint id PK
    uuid tenant_id FK
    uuid device_id FK
    varchar type "threshold/offline/anomaly/critical"
    varchar level
    varchar channel
    varchar dedup_key "UK среди активных"
    int notification_id
    varchar state "active/resolved"
    int count
    int pushes
    int escalations
    timestamptz first_ts
    timestamptz last_ts
    timestamptz acked_at
    timestamptz updated_at
  }
  push_tokens {
    varchar install_id PK
    uuid user_id FK
    varchar token
    varchar platform
    timestamptz updated_at
  }
  audit_log {
    bigint id PK
    timestamptz ts
    varchar action "claim_success, claim_failed, unclaim, factory_reset, pin_mismatch…"
    bool ok
    uuid device_id "без FK — переживает удаление"
    uuid user_id
    varchar ip
    jsonb detail
  }
```

Continuous aggregates (материализованные представления TimescaleDB, миграция 0002): `telemetry_1m`,
`telemetry_15m`, `telemetry_1h`, `telemetry_1d` — `(bucket, device_id, metric, min_value, max_value, avg_value, n)`,
`materialized_only = false` (свежий «хвост» досчитывается из сырых данных при запросе).

## Миграции

| Миграция | Что добавляет | Лаба |
|---|---|---|
| `0001_initial` | tenants, users, devices, telemetry (гипертаблица, сжатие через 7 дней), commands | 4–6 |
| `0002_aggregates` | 4 continuous aggregate + политики обновления + индексы `(device_id, metric, bucket DESC)` | 9 |
| `0003_provisioning` | поля жизненного цикла и claim у devices, `audit_log` | 10 |
| `0004_alerts` | alerts, push_tokens, `notification_prefs` | 11 |
| `0005_sync` | `updated_at` (триггер `clock_timestamp()`) + индекс `(updated_at, pk)` у devices/commands/alerts; `commands.queued_at/expires_at`; `devices.name_updated_at` | 12 |

## Индексы и обоснование

| Индекс | Таблица | Зачем |
|---|---|---|
| PK `(device_id, metric, ts)` | telemetry | идемпотентность ingest: дубль QoS 1 / повтор из буфера устройства не создаёт вторую точку (`ON CONFLICT DO NOTHING`) |
| `ix_telemetry_device_metric_ts` | telemetry | основной запрос графика: одна серия за период |
| `telemetry_ts_idx` (создаёт `create_hypertable`) | telemetry | отсечение чанков по времени |
| `ix_telemetry_{1m,15m,1h,1d}_series (device_id, metric, bucket DESC)` | агрегаты | график за 24 ч / 30 д / год читает ≤ 1000 строк |
| `uq_devices_tenant_key (tenant_id, device_key)` | devices | топик → устройство в границах тенанта; один device_key может быть в разных тенантах |
| `ix_devices_tenant_id`, `ix_devices_state`, `ix_devices_device_key` | devices | список тенанта, поиск при claim и ingest |
| `ix_{devices,commands,alerts}_updated_at (updated_at, pk)` | 3 таблицы | keyset-пагинация pull `/sync` без OFFSET |
| `ix_commands_device_id`, `ix_commands_status` | commands | история команд устройства, поиск pending |
| `ix_alerts_tenant_ts (tenant_id, last_ts)` | alerts | лента «События» |
| `uq_alerts_active_key (dedup_key) WHERE state='active'` | alerts | один активный алерт на причину — защита от шторма уведомлений на уровне БД |
| `ix_audit_device_ts`, `ix_audit_user_ts` | audit_log | расследование спора о владении |

## Партиционирование и хранение

- `telemetry` — гипертаблица, `chunk_time_interval = 1 day` (сейчас 373 чанка после генерации истории за год
  `scripts/gen_history.py`); запросы за период трогают только нужные чанки (ChunkAppend в планах ниже).
- Сжатие (columnstore): `compress_segmentby = 'device_id, metric'`, политика — чанки старше 7 дней
  (job 1000, раз в 12 ч). Сейчас: 3 257 182 строки занимают 79 МБ (`hypertable_size`), т. е. ≈ 25 Б/строку
  со сжатием против ≈ 70 Б без него (оценка из E-4).
- Агрегаты обновляются заданиями: 1m — раз в минуту (окно 3 ч), 15m — 15 мин (2 сут), 1h — час (7 сут),
  1d — сутки (35 сут).

### Retention-политика

На стенде **retention не включён** — сырые данные копятся (учебной истории нужен год для графиков Lab 9).
Целевая политика для production (расчёт объёма — `docs/analysis/performance.md`, E-4):

| Данные | Хранить | Команда TimescaleDB |
|---|---|---|
| telemetry (сырые) | 30 дней | `SELECT add_retention_policy('telemetry', INTERVAL '30 days');` |
| telemetry_1m | 90 дней | `add_retention_policy('telemetry_1m', INTERVAL '90 days')` |
| telemetry_15m | 1 год | `add_retention_policy('telemetry_15m', INTERVAL '1 year')` |
| telemetry_1h / 1d | 3 года / бессрочно | `add_retention_policy('telemetry_1h', INTERVAL '3 years')` |
| commands | 90 дней | задание `DELETE … WHERE updated_at < now() - 90 days` (не гипертаблица) |
| alerts (resolved) | 1 год | то же |
| audit_log | 3 года | юридически значимые записи о владении |

Обязательно: retention для `telemetry` должен быть **больше** окна обновления самого грубого агрегата, иначе
пересчёт 1d потеряет исходные данные (у 1d окно 35 дней → 30 дней сырых недостаточно, поэтому для 1d
пересчёт ограничивается `start_offset` ≤ retention, или retention сырых — 40 дней).

## EXPLAIN ANALYZE

Полный вывод — `docs/final/explain-analyze.txt` (2026-12-20, живая БД стенда, 3,26 млн строк телеметрии).

**Q1. График за 30 дней** (как в `app/routers/analytics.py`, агрегат `telemetry_1h`):

```sql
SELECT extract(epoch FROM bucket) AS t, min_value, max_value, avg_value
FROM telemetry_1h
WHERE device_id = :dev AND metric = 'temperature'
  AND bucket >= now() - interval '30 days' AND bucket < now()
ORDER BY bucket;
```

План: `Custom Scan (ChunkAppend)` по материализованной гипертаблице → `Index Scan Backward using
…_ix_telemetry_1h_series` в каждом чанке (только чанки периода) + `Append` с «хвостом» из сырых данных
(`Bitmap Index Scan on …ix_telemetry_device_metric_ts`, 98 строк, real-time aggregate).
**Planning 8,3 мс, Execution 1,75 мс**, 29 строк. Без агрегата тот же период — 159 мс p50 (Lab 9,
`server-bench.txt`: cagg 13,3 мс против live 159,4 мс wall-clock, в 12 раз).

**Q3 (в файле). Pull `/sync` — команды тенанта после курсора** (keyset, как в `app/routers/sync.py`):

```sql
SELECT c.* FROM commands c JOIN devices d ON d.id = c.device_id
WHERE d.tenant_id = :tenant AND c.updated_at <= now()
  AND (c.updated_at, c.command_id::text) > (:cursor_ts, :cursor_id)
ORDER BY c.updated_at, c.command_id::text LIMIT 200;
```

План: `Index Scan using ix_commands_updated_at` (условие курсора уходит в Index Cond) → `Hash Join` с
`Index Scan using ix_devices_tenant_id` → `Sort` → `Limit`. **Planning 2,6 мс, Execution 0,46 мс**, 200 строк.
Время не растёт с номером страницы (нет OFFSET). Sort остаётся из-за `command_id::text` в ORDER BY —
при росте таблицы можно убрать, сравнивая UUID как UUID в курсоре.

Дополнительно (Q2 в файле): сырые точки за 1 ч — 0,30 мс; планировщик выбрал `telemetry_ts_idx` (в
последнем чанке мало строк), а не составной индекс — на больших чанках выбор переключится.

## Локальная БД приложения (drift, `alerts.sqlite`)

`mobile/lib/core/db/app_database.dart`, `schemaVersion = 2`, схемы `mobile/drift_schemas/app/v1,v2`, тест
миграции v1 → v2 (`test/offline/migration_test.dart`). WAL + `busy_timeout` (пишут главный изолят и
background-изолят FCM), `journal_size_limit = 1 МБ`.

| Таблица | Ключ | Назначение |
|---|---|---|
| `cached_devices` | id (= device_key) | кеш устройств: имя, online, relay, readings, `updated_at`, scope (cloud/ble) |
| `telemetry_cache` | (device_id, metric, ts) | последние точки; ≤ 2000 на ряд и ≤ 7 дней (очистка после пачки и в workmanager) |
| `command_outbox` | command_id | очередь команд: status, attempts, next_attempt_at, expires_at, last_error |
| `sync_state` | scope | курсор, last_sync_at, last_error |
| `device_config` | device_id | desired / reported / base_version / conflict |
| `received_alerts` | id | история push (из v1, Lab 11) |

Размер после суток потока (5 × 3 метрики раз в 10 с, фикстура): с лимитом 30 000 строк — 2,4 МБ данных,
3,6 МБ файл+WAL; без лимита — 10,2 МБ и линейный рост (`docs/lab12/db-size.txt`).

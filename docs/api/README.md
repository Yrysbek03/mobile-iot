# 7. API Documentation

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Спецификация: **`docs/api/openapi.json`** (OpenAPI 3.1, сгенерирована FastAPI 2026-12-20:
`curl localhost:8000/openapi.json`), интерактивно — `http://localhost:8000/docs` (Swagger UI) на стенде.
Приложение ходит через Caddy: `https://<host>:8443/api/v1/…` (TLS 1.2/1.3, SPKI-пин).

## Эндпоинты

| Метод и путь | Назначение | Доступ | Успех | Ошибки (code) |
|---|---|---|---|---|
| `GET /healthz`, `GET /readyz` | liveness / readiness (БД, MQTT) | открыто | 200 | 503 |
| `POST /api/v1/auth/register` | регистрация: новый пользователь + свой арендатор (роль admin в нём) | открыто, 5/ч с IP; `ALLOW_REGISTRATION=false` выключает | 201 `UserOut` | 403 `registration_disabled`, 409 `email_taken`, 422, 429 `rate_limited` |
| `POST /api/v1/auth/login` | вход: пара JWT | открыто, 30 попыток / 15 мин на email | 200 | 401 `Invalid email or password`, 422 (тело не прошло валидацию, пароль < 8 символов), 429 `rate_limited` |
| `POST /api/v1/auth/refresh` | ротация refresh, reuse detection | refresh-токен | 200 | 401 (семья отозвана) |
| `POST /api/v1/auth/logout` · `/logout-all` | отзыв семьи / всех семей пользователя | JWT | 204 | 401 |
| `GET /api/v1/auth/me` | текущий пользователь | JWT | 200 | 401 |
| `GET /api/v1/devices?limit&offset` | устройства тенанта | JWT, свой тенант | 200 `{items,total}` | 401 |
| `GET /api/v1/devices/{id}` | карточка (`id` = UUID или device_key) | JWT, свой тенант | 200 | 404 (чужое = несуществующее) |
| `GET /api/v1/devices/{id}/state` | последнее состояние (Redis) | то же | 200 | 404 |
| `GET /api/v1/devices/{id}/telemetry?metric&since&from&to&limit≤1000` | история (catch-up WS) | то же | 200 | 404, 422 |
| `GET /api/v1/devices/{id}/telemetry/series?metric&from&to&bucket` | ряд для графика, ≤ 1000 точек, агрегаты 1m/15m/1h/1d | то же; `explain=true` — только role `admin` | 200 | 403, 404, 422 `raw_range_too_large` |
| `POST /api/v1/devices/{id}/commands` | команда устройству | то же | 202 | 404, 409 `command_replay`, 410 `expired`, 422 `stale_command`, 429 `rate_limited` |
| `GET /api/v1/devices/{id}/commands` · `/{command_id}` | история / статус команды | то же | 200 | 404 |
| `GET /api/v1/devices/{id}/config` | digital twin: desired, reported, состояние | то же | 200 | 404 |
| `PATCH /api/v1/devices/{id}/config` (`PUT` — совместимость с Lab 6) | имя/помещение сразу (LWW), остальное через устройство с `version` | то же | 200 | 404, 409 `version_conflict`, 422 `threshold_order` |
| `POST /api/v1/devices/claim` | привязать по QR (секрет + pop) | JWT | 201 / 200 (повтор своим) | 403 `invalid_claim`, 409 `already_claimed`/`device_offline`, 410 `claim_expired`, 429 `rate_limited` |
| `DELETE /api/v1/devices/{id}/claim` | unclaim | JWT, владелец или `admin` | 200 | 403 `not_owner`, 404 |
| `GET /api/v1/devices/{id}/audit` | аудит claim/unclaim | JWT, свой тенант | 200 | 404 |
| `POST /api/v1/factory/devices` · `/{id}/reset` | выпуск устройства / factory reset | заголовок `X-Factory-Token` (пустой токен = эндпоинты выключены) | 201 / 200 | 401 `factory_auth` |
| `POST /api/v1/push/register` · `DELETE /push/register/{install_id}` | FCM-токен установки | JWT | 204 | 401 |
| `GET /api/v1/alerts` · `POST /alerts/{id}/ack` | история событий тенанта / подтверждение | JWT, свой тенант | 200 | 404 |
| `GET` · `PUT /api/v1/notifications/prefs` | отключённые типы, тихие часы | JWT | 200 | 422 |
| `POST /api/v1/security/events` | событие с клиента (`pin_mismatch`) → audit_log | JWT | 202 | 422 |
| `GET /api/v1/sync?cursor&limit≤500` | изменения после курсора (devices, commands, alerts) | JWT, свой тенант | 200 `{devices,commands,alerts,cursor,has_more,full,server_time}` | 422 `bad_cursor` |
| `WS /ws/telemetry` (нет в OpenAPI) | live-события; `{"op":"auth"}` первым сообщением, `subscribe`/`unsubscribe` ≤ 50 своих устройств | access-токен | — | `{"type":"error","code":"unauthorized"/"bad_op"}`, close |

## Модель ошибок

Все ошибки бизнес-логики — машиночитаемый `code` + человекочитаемый `message` (`app/provisioning.py: fail()`):

```json
HTTP/1.1 409 Conflict
{"detail": {"code": "command_replay", "message": "command_id уже использован для другой команды."}}
```

Приложение показывает **свой** текст по `code` (`core/network/api_error_mapper.dart`), а не «Error 409»;
`message` — для логов и Swagger. Исключения из формата: ошибки валидации FastAPI (422, `detail` — массив
pydantic) и `401 Not authenticated` с `WWW-Authenticate: Bearer`. Классификация на клиенте (Lab 12,
`sync_errors.dart`): сеть, таймаут, 5xx, 429 — **устранимые** (повтор с backoff); 400/403/404/409/422 —
**неустранимые** (команда `failed`, текст пользователю); 410 — `expired`.

## Версионирование

- Версия в пути: `/api/v1`. Несовместимое изменение (удаление поля, смена смысла, новый обязательный
  параметр) → `/api/v2`, `v1` живёт, пока доля старых клиентов не упадёт ниже порога (мобильный клиент
  нельзя обновить принудительно у всех).
- В пределах v1 — только добавляющие изменения: новые поля в ответах (клиент игнорирует неизвестные поля —
  поведение `json_serializable` по умолчанию), новые необязательные параметры. Так добавлены
  `queued_at`/`expires_at` команд и `/sync` в Lab 12 без поломки клиентов Lab 6–11.
- `PUT /config` оставлен как псевдоним `PATCH` для клиента Lab 6.

## Идемпотентность

| Операция | Ключ | Поведение |
|---|---|---|
| `POST /commands` | `command_id` (UUID, генерирует клиент) | повтор с тем же телом → тот же ответ (команда не дублируется на устройстве); тот же id с **другим** телом → 409 `command_replay` |
| устройство | `command_id` | помнит выполненные id, повтор QoS 1 не исполняет (`"duplicate": true`) |
| `POST /devices/claim` | (device_id, user) | повтор владельцем → 200 (ответ потерялся — не ошибка) |
| ingest телеметрии | PK `(device_id, metric, ts)` | дубль отбрасывается |
| `PATCH /config` | `version` (base) | старая база → 409 `version_conflict` (UI выбора) |
| `GET` | — | безопасны; `RetryInterceptor` повторяет только идемпотентные методы |

## Rate limits

| Что | Лимит | Ответ |
|---|---|---|
| Команды на устройство | 30 / мин (`command_rate_per_min`) | 429 `rate_limited` + `Retry-After`; outbox уважает его как устранимую ошибку |
| Свежесть команды | `client_ts` в пределах ±5 мин (`command_clock_skew_sec`) | 422 `stale_command` (защита от replay перехваченного запроса) |
| Claim | 60 вызовов / 10 мин на пользователя; 10 неверных секретов / ч на пользователя, 20 на устройство | 429 + `Retry-After` |
| WS-подписка | ≤ 50 устройств на соединение, auth ≤ 5 с | `over_limit` в ответе / close |
| Вход `/auth/login` | 30 попыток / 15 мин на email (`login_attempts_per_15min`), считаются все попытки | 429 `rate_limited` + `Retry-After` (проверено: 29 × 401, затем 429 — `docs/final/register-check.txt`) |
| Регистрация | 5 / ч с одного IP | 429 `rate_limited` |

Счётчики — в Redis (общие для инстансов), без Redis — в памяти процесса. Проверено `scripts/security_checks.py`
(25/25, 2026-12-20): принято 29, затем 429.

## Роли и тенанты

Каждый эндпоинт с `{device_id}` проходит зависимость `DeviceDep` (`app/deps.py`): устройство ищется **в тенанте
пользователя**; чужое устройство неотличимо от несуществующего (404, а не 403 — нельзя перечислять). Роли:
`operator` (по умолчанию) — всё в своём тенанте; удалить устройство (unclaim) может только владелец
(`owner_id`) или `admin`; `explain=true` у рядов — только `admin`. Завод — отдельный секрет
`X-Factory-Token`, не JWT. BOLA по REST, WS и алертам проверяется `security_checks.py` (у A с валидным токеном
нет доступа к устройству, команде и алерту B).

## Примеры

```bash
TOKEN=$(curl -s -X POST localhost:8000/api/v1/auth/login -H 'Content-Type: application/json' \
  -d '{"email":"demo@miot.local","password":"demo12345"}' | jq -r .access_token)

curl -s -H "Authorization: Bearer $TOKEN" localhost:8000/api/v1/devices | jq '.items[0]'

curl -s -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  localhost:8000/api/v1/devices/dev-000/commands \
  -d "{\"command_id\":\"$(uuidgen)\",\"type\":\"relay\",\"params\":{\"on\":true},\"ttl_sec\":120,
       \"client_ts\":\"$(date -u +%FT%TZ)\"}"

curl -s -H "Authorization: Bearer $TOKEN" "localhost:8000/api/v1/sync?limit=200" | jq '.cursor, .has_more'
```

Время ответа под нагрузкой — `docs/analysis/performance.md` (GET /devices, n = 300: p50 4,5 мс, p99 9,3 мс).

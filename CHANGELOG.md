# CHANGELOG

Формат: версия — дата (по файлам отчётов) — что добавлено. Подробности — `docs/labNN/report.md`.

## 1.0.0 — 2026-12-20 — Final Project
- 14 документов Final (`docs/architecture`, `docs/api`, `docs/security/threat-model.md`, `docs/decisions`,
  `docs/analysis/performance.md`, `docs/testing`, `docs/deployment`, `docs/user-manual.md`), корневой README.
- **Безопасность:** найден и закрыт флагом cross-tenant auto-provisioning по MQTT — `MQTT_AUTO_PROVISION`
  (`true` стенд, `false` production), тест `backend/tests/test_mqtt_ingest.py` (threat model T-05).
- **Регистрация** `POST /api/v1/auth/register` (новый пользователь — свой арендатор; `ALLOW_REGISTRATION`) —
  экран регистрации в приложении был, а эндпоинта не было (чек-лист практики 15, п. 6). **Лимит входа** 30 попыток /
  15 мин на email (threat model T-03). Тесты `backend/tests/test_auth_register.py`.
- **Приложение:** локальный кеш привязан к пользователю (`ensureCacheOwner`) — после истечения сессии новый
  пользователь на том же телефоне видел кеш прежнего (threat model T-24), тест `cache_owner_test.dart`.
- `scripts/lab12_sync_check.py`: инвариант keyset-обхода на живом стенде — повтор устройства допустим, если оно
  изменилось во время обхода (флейк 16/17 → 17/17).
- **Provisioning:** счётчик анти-replay строго растёт — повтор с верным паролем в ту же секунду после
  `e:auth_failed` больше не отклоняется как `e:replay` (приложение `BleProvisioner` и `scripts/provision_e2e.py`),
  регрессионный тест.
- `scripts/smoke.sh`: проверка MQTT учёткой backend при включённом ACL (было «not authorised» после Lab 6).
- `scripts/experiments.py`: p99 в отчётах; замеры Final в `docs/final/` (API, WS, команда → ack, EXPLAIN ANALYZE,
  миграции на пустой БД).
- Lab 12, этап 3: замер батареи фаз bg, регрессия Lab 10–11 (security 25/25, prov-e2e 26/26).

## 0.12.0 — 2026-12-14 — Lab 12: Offline + Sync
drift `AppDatabase` v2 (кеш, outbox, sync_state, device_config), `SyncEngine` push → pull с мьютексом и backoff,
`GET /api/v1/sync` (keyset-курсор), 410 для просроченных команд, конфликты (server-authoritative / version / LWW),
`connectivity_plus` + `/healthz` + captive portal, workmanager 15 мин, баннер, экран «Очередь», миграция 0005.

## 0.11.0 — 2026-11-15 — Lab 11: Push + Security
FCM (4 типа × 3 состояния), rule engine (гистерезис, delay_on, cooldown, эскалация), deep links; HTTPS через Caddy,
SPKI-пиннинг в рукопожатии + запасной пин, mTLS Mosquitto :8883, BOLA-проверки, replay/rate limit команд,
logout с отзывом refresh, MASVS L1, миграция 0004.

## 0.10.0 — 2026-11-15 — Lab 10: Provisioning
QR (CRC-8), Wi-Fi по BLE в AES-GCM-конверте, claim с proof-of-presence, ротация секрета, аудит, desired/reported,
unclaim и factory reset, миграция 0003.

## 0.9.0 — 2026-11-10 — Lab 8–9: BLE + аналитика
GATT-профиль, фрагментация под MTU, конверт с защитой от replay, режим «Локально»; continuous aggregates
1m/15m/1h/1d, LTTB, p95, CSV, кеш рядов drift, миграция 0002.

## 0.7.0 — 2026-10-19 — Lab 1–7
Дашборд, обработка телеметрии (Dart), навигация go_router, Clean Architecture + Riverpod, REST (dio, retry,
circuit breaker), JWT с ротацией refresh, MQTT (QoS, retained, LWT, ACL), WebSocket с подпиской по видимости,
throttle 4 Гц, catch-up, Redis fan-out.

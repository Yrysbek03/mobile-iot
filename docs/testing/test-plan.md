# 12. Test Plan

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

## Итог прогона (2026-12-20)

| Набор | Команда | Результат |
|---|---|---|
| Flutter unit + widget + golden | `cd mobile && flutter test` | **348 passed, 13 skipped** (skip — e2e против стенда, включаются переменными `PROV_E2E=1` и т. п.) |
| Flutter integration (эмулятор + стенд) | `./run.sh offline-it` | 3/3 (`docs/lab12/integration-tests.txt`, 2026-12-14) |
| Backend pytest | `docker run … miot-backend python -m pytest -q tests` | **57 passed** |
| Безопасность на живом стенде | `.venv/bin/python scripts/security_checks.py` | **25/25** (`docs/lab12/regression-lab11.txt`) |
| Provisioning e2e (Python-клиент + код приложения) | `./run.sh prov-e2e` | **26 PASS / 0 FAIL**, app-e2e 5/5 (`docs/lab10/e2e.txt`, `app-e2e.txt`) |
| Offline-sync backend на стенде | `./run.sh sync-check` | 17/17 (`docs/lab12/sync-checks.txt`) |
| Статический анализ | `flutter analyze` | без error/warning (см. конец документа) |

## Стратегия и пирамида

```mermaid
flowchart TB
  E2E["E2E на живом стенде — 5 скриптов<br/>security_checks 25, provision_e2e 26, lab12_sync_check 17, mqtt_tls_check, push_matrix 12"]
  IT["Integration (эмулятор + стенд) — 3 сценария offline + 2 бенча"]
  W["Widget + golden — ≈ 60<br/>состояния списка, карточка, баннер, очередь, конфликт, provisioning-экраны"]
  U["Unit (чистый Dart) — ≈ 290 + backend pytest 57<br/>outbox, backoff, sync engine, конфликты, парсер, rules, BLE-кодек, конверт, фрагментатор, пиннинг"]
  E2E --> IT --> W --> U
```

Принципы:
1. **Домен тестируется без Flutter** (чистый Dart, `test/unit`, `test/offline/*domain*`, `test/ble`), покрытие
   domain ≥ 75 % (факт 80,9 %).
2. **Время — через `fake_async` и `clock`**: backoff «2 с», TTL 120 с, таймаут команды 15 с проверяются без
   ожидания (`sync_engine_test.dart`). Урок 19.12: два теста кеша с фиксированной датой «состарились» через
   11 дней — все тесты кеша теперь под `withClock(Clock.fixed(...))`.
3. **Транспорт мокается на границе интерфейса**, а не HTTP-библиотеки: `FakeBleService` (с проверкой replay),
   fake WS/MQTT-транспорт, `MockDeviceRepository`, in-memory drift (`NativeDatabase.memory()`).
4. **Спецификации до кода** (Lab 12): 6 тестов из таблицы конфликтов практики 14 написаны до реализации
   (`test/offline/sync_spec_test.dart`, `backend/tests/test_sync.py`).
5. **Проверка на живом стенде** — то, что моки не ловят: Mosquitto 2.1 отвечает «Granted» на запрещённую
   подписку (проверять доставку), dio `validateCertificate` после отправки запроса (mitmproxy), FCM в stopped-state.

## Что мокается

| Зависимость | Чем заменяется | Где |
|---|---|---|
| REST backend | `MockDeviceRepository`, `ScriptedApi`, fake `SyncRemote` | widget-, provisioning-, offline-тесты |
| WebSocket / MQTT | fake connector / `MqttTransport`-заглушка с управляемыми событиями | `test/realtime` |
| BLE | `FakeBleService` + `FakePeripheral` (MTU, исходы Wi-Fi, replay-guard), TCP-мост к Python-периферии | `test/ble`, `test/provisioning` |
| Сеть / connectivity | fake `ConnectivitySource`, управляемый `/healthz` | `network_monitor_test.dart` |
| БД | drift `NativeDatabase.memory()`, сохранённые схемы `drift_schemas/` для миграций | `test/offline` |
| Часы | `fake_async`, `withClock` | sync engine, кеш, TTL |
| Secure storage | `MemoryKv` | auth, provisioning |
| TLS | локальный сервер с сертификатами стенда, mitmproxy | `test/security` |

## Перечень тестов по уровням

| Каталог / файл | Тестов | Уровень | Что покрывает (требование) |
|---|---:|---|---|
| `test/unit` (parser, pipeline, streams, rules) | 37 | unit | Lab 2: парсинг, дедупликация `(device, ts)`, окно min/max/avg, throttle, gap, гистерезис, EWMA |
| `test/widget` | 17 | widget | Lab 1/3: loading/empty/error/stale, карточка, навигация, настройки |
| `test/golden` | 1 (несколько вариантов) | golden | карточка устройства — неизменна при смене транспорта |
| `test/network` | 18 | unit | Lab 4: DTO/мапперы формата курса, retry только идемпотентных, circuit breaker, маппинг ошибок |
| `test/auth` | 11 | unit | Lab 5: refresh с очередью (3 × 401 → 1 refresh), выход при отказе, офлайн-восстановление сессии |
| `test/realtime` | 13 | unit | Lab 6/7: MQTT clientId, QoS, retained/LWT; WS auth первым сообщением, backoff, catch-up, polling-деградация |
| `test/ble` | 57 | unit | Lab 8: GATT-кодек (0x8000 → null), фрагментатор MTU 23/185, AES-GCM-конверт (replay, направление, downgrade), FSM связи, мост к Python |
| `test/analytics` | 57 | unit + widget | Lab 9: LTTB, бакеты, p95, CSV, кеш рядов, экран аналитики |
| `test/provisioning` | 31 (+1 e2e skip) | unit + widget | Lab 10: QR+CRC, BleProvisioner (ошибки Wi-Fi, таймауты, чужой QR, **счётчик в ту же секунду**), контроллер claim (ретраи, 409/410), desired/reported |
| `test/security` | 17 | unit | Lab 11: SPKI-пин в рукопожатии, запасной пин, событие pin_mismatch, mitm-сценарии |
| `test/offline` | 85 | unit + widget | Lab 12: 6 спецификаций, автомат outbox (все переходы), классификация ошибок, backoff, TTL, 4 кейса конфликтов, лимит кеша, push → pull, дедупликация, миграция v1 → v2, баннер/очередь/конфликт/возраст данных (widget 10), семантика баннера |
| `integration_test/offline_sync_test.dart` | 3 | integration | офлайн-команда → sync → confirmed; долгий офлайн → expired; конфликт порога |
| `integration_test/dashboard_perf_test.dart`, `sync_bench_test.dart` | 2 | perf | кадры дашборда (13b), время синхронизации (13d) |
| `backend/tests` | 57 | unit | rules (дебаунс), analytics (выбор бакета, LTTB), provisioning (QR, crc, секреты), sync (курсор, TTL, конфликты, LWW), **mqtt_ingest (неизвестное устройство отбрасывается)**, **auth_register (регистрация, лимит входа)** |

## Матрица «требование → тест»

| Требование (силлабус) | Unit / widget | Integration / e2e |
|---|---|---|
| R1 Дашборд, состояния online/offline/stale/unknown (Lab 1, 3) | `test/widget/device_list_states_test.dart`, golden | скриншоты `docs/lab01–03` |
| R2 Обработка телеметрии: валидация, дедупликация, окна, пороги (Lab 2) | `test/unit/*` | `run.sh bench` (CLI) |
| R3 REST: retry, circuit breaker, ошибки (Lab 4) | `test/network/network_test.dart` | `docs/lab04/api-load.txt` |
| R4 Регистрация, вход, JWT, refresh с очередью, secure storage (Lab 5, Final) | `test/auth/auth_test.dart`, `test_auth_register.py` |
| R4a Кеш принадлежит одному пользователю: смена аккаунта стирает кеш, очередь, курсор (Final, T-24) | `test/auth/cache_owner_test.dart` + ручная проверка `docs/final/cache-owner-check.txt` | `docs/lab05/refresh-flow.txt`, `proof-shared-prefs.txt` |
| R5 MQTT: QoS, retained, LWT, команда с ack (Lab 6) | `test/realtime/mqtt_source_test.dart` | `docs/lab06/lwt.txt`, `cmd-latency.txt`, `acl.txt` |
| R6 WS live, throttle 4 Гц, реконнект, catch-up (Lab 7) | `test/realtime/ws_source_test.dart`, `test/unit/streams_test.dart` | `docs/lab07/ws-load.txt`, `fanout.txt`, `docs/final/bench-ws.txt` |
| R7 BLE: профиль, MTU, команды, replay (Lab 8) | `test/ble/*` | `test/ble/sim_bridge_test.dart` (Python-периферия) |
| R8 Аналитика: агрегаты, LTTB, p95, CSV (Lab 9) | `test/analytics/*`, `backend/tests/test_analytics.py` | `docs/lab09/server-bench.txt` |
| R9 Provisioning + claim + desired/reported (Lab 10) | `test/provisioning/*`, `test_provisioning.py` | `provision_e2e.py` (26), `sim_provisioning_e2e_test.dart` |
| R10 Push: 4 типа × 3 состояния, дебаунс (Lab 11) | `backend/tests/test_rules.py` | `push_matrix.sh` (12/12), `debounce_calc.py` |
| R11 Security: пиннинг, BOLA, replay, rate limit, mTLS (Lab 11) | `test/security/*`, `test_mqtt_ingest.py` | `security_checks.py` (25), `mqtt_tls_check.py`, mitmproxy |
| R12 Offline: outbox, sync, конфликты, миграция (Lab 12) | `test/offline/*`, `test_sync.py` | `offline_sync_test.dart` (3), `lab12_sync_check.py` (17), демо Airplane Mode |

## Покрытие

`./run.sh coverage` (lcov, `docs/lab12/coverage.txt`, 2026-12-14):

| Область | Строк | Покрытие |
|---|---:|---:|
| Весь domain (`lib/**/domain`, без сгенерированного) | 748 / 925 | **80,9 %** (цель ≥ 75 %) |
| `features/sync/domain` | 102 / 111 | 91,9 % |
| `features/sync` (все слои) | 956 / 1176 | 81,3 % |
| Всё приложение | 5130 / 8506 | 60,3 % |

## Известные непокрытые области и почему

| Область | Покрытие | Почему не покрыто / чем закрыто |
|---|---|---|
| `background_sync.dart` (workmanager) | 0 % | исполняется в отдельном изоляте ОС; проверено вручную по logcat (`BG-SYNC skip: приложение активно`, запуск раз в 15 мин) |
| `sync_api.dart` (REST-клиент /sync) | 3 % | тонкий слой dio; покрыт integration-тестами и `lab12_sync_check.py` против живого backend |
| `sync_providers.dart` | 25 % | связывание Riverpod; покрыто widget-тестами экранов косвенно |
| FCM-обработчики, каналы уведомлений | низкое | нужен Google Play Services; проверено матрицей 12 сценариев на эмуляторе (`push-matrix.txt`) |
| Реальное BLE-радио (flutter_blue_plus) | — | физического ESP32/телефона нет; протокол проверен через TCP-мост к Python-периферии |
| Doze / App Standby / OEM-ограничения фона | — | эмулятор не воспроизводит; `[ЗАПОЛНИТЬ: проверка на телефоне]` |
| iOS | — | сборка не делалась (нет macOS-подписи/устройства) |
| Нагрузка > 100 WS-клиентов, > 5 устройств на телефоне | — | расчёт E-1/E-2 в `performance.md`, не измерение |

## Как добавить тест

Новый сценарий — сначала unit на правило в `domain` (чистый Dart), затем widget на состояние экрана с
`ProviderScope(overrides)`, и только если нужно — integration в `integration_test/` (обвязка
`integration_test/support/rig.dart`: вход, стенд, airplane mode через adb).

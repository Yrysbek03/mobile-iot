# План оставшихся работ

Неделя 14 = **Lab 12** (последняя лаба силлабуса), неделя 15 = **Final Project** (14 документов + защита).
Силлабус уже выжат сюда — `SYLLABUS.md` открывать только для точечной сверки (`grep -n`).
Порядок: Lab 12 (часть А) → документы Final Project (часть Б). Общие правила и грабли стенда — `CLAUDE.md`.

---

## А. Lab 12. Offline Mode + Synchronization

**Цель:** приложение полностью работает без сети и корректно синхронизируется; тесты на всех уровнях.
**Результаты:** `docs/lab12/report.md` (+ `*.txt`, `screenshots/`, запись экрана), `docs/analysis/lab12-offline-performance.md`, `docs/architecture/offline-sync.md` (практика 14).

### Этапы (по одному на чат: «лаб 12-нің 1-кезеңін жаса»)

Каждый этап заканчивается «зелёным» состоянием: `flutter analyze` без error/warning, `flutter test` и backend pytest проходят, стенд работает. В конце этапа — отметить `[x]` ниже и дописать строку «Сделано / осталось» (2–5 пунктов: что изменилось, где, какие грабли), чтобы следующий чат продолжил без разведки.

- [x] **Этап 1. Основа** — А2 (`docs/architecture/offline-sync.md` + 6 тестов-спецификаций до кода), А3 шаги 1–5, 11; backend: миграция 0005 (`updated_at`), `GET /api/v1/sync`, `created_at`/`expires_at` у команд (риск А1.1), тесты backend; unit-тесты outbox/backoff/классификации/TTL/конфликтов/лимита кеша/порядка push→pull. Самый большой этап: перевод репозиториев на `watch()` из drift — идти по одному источнику (REST → WS/MQTT → BLE), после каждого гонять весь `flutter test`.
  - Сделано (2026-12-08): `docs/architecture/offline-sync.md`; backend — `0005_sync` (`updated_at` через триггер `clock_timestamp()`, `commands.queued_at/expires_at`, `devices.name_updated_at`), `app/sync.py`, `GET /api/v1/sync` (keyset по `(updated_at, id)` на каждую сущность, окно оседания 1 с, `full` без курсора), `410 expired`, `409 version_conflict` по полям + LWW имени в `PATCH /config`; `scripts/lab12_sync_check.py` 17/17, `security_checks.py` 25/25 (+ проверка 410), pytest 52.
  - Мобильная часть: `lib/core/db/app_database.dart` — `AppDatabase` v2 в том же `alerts.sqlite` (v1 = Lab 11; `AlertsDatabase` теперь typedef, `AlertStore` — extension), схемы `drift_schemas/app/v1,v2` + `test/generated_migrations/`; `lib/features/sync/` — домен (`outbox.dart` автомат, `sync_errors.dart` классификация + `RetryPolicy`, `conflicts.dart`), data (`OutboxStore`, `TelemetryCacheStore` 2000/7 дн, `DriftDeviceStore` — UI читает drift `watch()`, `SyncEngine` push→pull с мьютексом и таймером backoff, `DriftSyncLocal`, `SyncApi`). `DeviceRepositoryImpl`: `refresh()` = `SyncEngine.sync()`, команды → outbox (фазы `queued`/`expired`); BLE пишет в drift `scope=ble`. Офлайн-вход: профиль в secure storage, `restoreSession` без сети не разлогинивает. Logout → `clearUserData()`.
  - Тесты: `test/offline/` 61 (6 спецификаций, домен, engine c `fake_async`, кеш, репозиторий, миграция v1→v2) + 2 в `test/auth`; всего `flutter test` 320 + 12 skip. `run.sh sync-check`, `run.sh offline-tests` → `docs/lab12/*.txt`.
  - Грабли: record-сравнение в тестах не сравнивает Map глубоко; время в drift — мс (backoff в fake_async «2 с» = 1.9996 с); `_Meta` по умолчанию `fromCache=true` — после pull явно `false`; `sqlite3_flutter_libs` не нужен (sqlite3 3.x собирает sqlite через build hooks). `CommandController`: таймаут 15 с считается от `sent`, на `sending` — 30 с (push+pull).
  - Эмулятор (место освобождено): `docs/lab12/emulator-check.txt` + `screenshots/01–04` — холодный старт без сети (вход + кеш + баннер), команда офлайн → queued → сеть → sent (+27 с) → confirmed (+32 с), на сервере `ttl_sec` = остаток (69/84 с); просрочка через 130 с → expired, на сервер не ушла. По ходу исправлено: сортировка списка по `device_key` (а не по `updated_at` из `/sync`), баннер «нет связи» висел после успешного pull без изменений (`DriftDeviceStore.markFresh`, тест).
  - Осталось на этап 2 (видно на эмуляторе): отправка после возврата сети ждёт backoff → `connectivity_plus`; в офлайне карточки показывают кешированное «В сети»; статус queued/expired на кнопке гаснет через 4 с → статусы outbox на карточке и экран «Очередь». Нет триггеров (connectivity/resumed/workmanager), баннера, экрана «Очередь», UI конфликта — этап 2 (`SyncEngine.watchQueue/watchPendingCount/resolveConflict`, `DriftSyncLocal.watchConflict` уже есть). Тест миграции v1→v2 уже сделан (`test/offline/migration_test.dart`).
- [x] **Этап 2. UI и проверка** — А3 шаги 6–10 (триггеры, `connectivity_plus`, `workmanager`, `/healthz` и captive portal, баннер, экран «Очередь» с отменой, статусы на карточках, UI выбора при конфликте конфигурации); widget ≥ 6, integration ≥ 3 (`mobile/integration_test/`, эмулятор + стенд), тест миграции v1→текущая, покрытие домена; демо Airplane Mode с записью экрана (шаг 14); `run.sh offline-demo`.
  - Сделано (2026-12-08…14): `NetworkMonitor` (`connectivity_plus` + `/healthz` 3 с через пиннинг, captive portal), `SyncTriggers` (сеть → `sync(now)` + закрытие breaker, resumed), workmanager 15 мин (`background_sync.dart`, в logcat `BG-SYNC skip: приложение активно`), баннер над вкладками + «Очередь: N», экран «Очередь» (отмена/повтор/решить), статусы outbox на карточке и в детали, «Было: в сети», конфликт порога на `device_config_screen`. Тесты: widget 10, integration 3/3 на эмуляторе (`integration_test/offline_sync_test.dart`, обвязка `support/rig.dart`), покрытие domain 80,9 %. Демо Airplane Mode: `scripts/lab12_offline_demo.py` (+ `scripts/adbui.py` — драйвер UI через uiautomator), 3 команды → «Выполнено ✓» за 12,2 с, видео `docs/lab12/lab12-offline-demo.mp4`.
  - Грабли: баннер не попадал в дерево доступности (BlockSemantics от ModalBarrier вкладки) → `Semantics(container)` в `HomeShell`; `flutter drive --profile` на эмуляторе только с `--no-dds`; эмулятор API 36 рендерит программно (SwiftShader) — raster-время условное; zsh не делит `$D` с несколькими `--dart-define` → массив `STAND_DEFINES` в `run.sh`.
- [x] **Этап 3. Измерения и отчёт** — шаг 13 a–d (батарея 2 ч + 2 ч запускать в фоне сразу в начале этапа, пока делается остальное), `run.sh sync-bench`, `run.sh lab12`, `docs/analysis/lab12-offline-performance.md`, `docs/lab12/report.md` с ответами на 10 вопросов; финальный прогон `security_checks.py` и `prov-e2e` (не сломано ли Lab 10–11); обновить таблицу статуса в `CLAUDE.md`.
  - Сделано (2026-12-14…20): `run.sh sync-bench/frame-bench/db-size/battery/lab12`, `docs/analysis/lab12-offline-performance.md`, `docs/lab12/report.md` (10 ответов). Батарея: fg 0,326 мА·ч / 1,18 МБ; bg с закрытым WS 0,108; bg с открытым WS 0,056 — на эмуляторе API 36 обе bg-фазы «cached» 99,9 % (cached apps freezer), выигрыша от закрытия WS не видно; описано честно. Регрессия: security 25/25, prov-e2e 26/26, sync-check 17/17.
  - Грабли: хост засыпает → `caffeinate -dims` + продолжение фаз (`PHASES=bg_closed,bg_open ./run.sh battery`); флейк анти-replay в provisioning (счётчик в ту же секунду) — исправлен в приложении и скрипте; `sync-check` keyset-инвариант на живом стенде.

### А0. Что уже есть в коде (не переделывать с нуля)

- drift: `features/analytics/data/drift_series_cache.dart` (`AnalyticsDatabase`, кеш рядов, Lab 9) и `features/notifications/data/alert_store.dart` (`AlertsDatabase`, `alerts.sqlite`, WAL, пишет и background-изолят FCM, Lab 11).
- Устройства: `DeviceRepositoryImpl` + `LiveDeviceStore` (память) + `DeviceRemoteDataSource` (REST, ETag); live — `WsRealtimeSource`/MQTT пишут в `LiveDeviceStore`.
- Команды: `RestCommandGateway` (`POST /devices/{id}/commands`, клиентский `command_id` — идемпотентность), `CommandController` (idle→sending→sent→acked|failed|timeout), `CommandRequest` на backend: `command_id`, `ttl_sec ≤ 3600`, `client_ts`.
- Конфигурация: `PATCH /devices/{id}/config` с `version`, состояния synced/applying/rejected/queued/timeout (Lab 10, `device_config_screen.dart`).
- Сеть: `RetryInterceptor` (только идемпотентные), `CircuitBreakerInterceptor`, `backoff.dart`, `/healthz`.
- В `pubspec.yaml` **нет**: `connectivity_plus`, `workmanager`, `integration_test`, `sqlite3_flutter_libs` — добавить.

### А1. Риски, которые надо учесть сразу

1. **Lab 11 отклоняет команды с `client_ts` старше ±5 мин (422 `stale_command`).** Outbox отправляет через часы → слать `client_ts` = момент отправки, а время создания и `expires_at` — отдельными полями (`created_at`, `expires_at`); backend: команда с `expires_at < now` → 410 `expired` (не выполнять). Обновить `CommandRequest` и тест `security_checks.py`.
2. Rate limit 30 команд/мин на устройство (Lab 11) — outbox из 20 команд на одно устройство проходит, но push должен уважать 429 + `Retry-After` (устранимая ошибка, backoff).
3. Курсор pull: на backend нет `updated_since`. Нужна миграция `0005`: `updated_at` (+ индекс) у `devices`, `commands`, `alerts`; эндпоинт `GET /api/v1/sync?cursor=<iso|opaque>&limit=` → `{devices, commands, alerts, cursor}` в границах тенанта (BOLA — как везде через `user.tenant_id`).
4. Две БД пишут два изолята — оставить WAL + `busy_timeout`; новую `AppDatabase` делать в одном файле с алертами или переносить `ReceivedAlerts` в неё миграцией (тест миграции обязателен).
5. Профилировать только `--profile`, не debug (типичная ошибка №9).

### А2. Решения из практики 14 (заполнить `docs/architecture/offline-sync.md` до кода)

Сценарий: 6 ч offline; локально (а) включить реле, (б) порог 25→27, (в) переименовать; на сервере расписание вкл/выкл реле, owner поставил порог 30; устройство было offline 16:00–17:30 с буфером телеметрии.

| Действие | TTL | При sync | Конфликт | Стратегия | Пользователь видит |
|---|---|---|---|---|---|
| Включить реле (команда) | 2 мин | не отправлять, если `expires_at` прошёл | состояние изменило расписание | **server-authoritative** | «Команда просрочена и не была выполнена» + «Повторить» |
| Порог 25→27 (desired) | нет (это состояние) | отправить с `base_version` | сервер уже v(30) новее base | **version-based** | диалог конфликта: «Ваше 27 / на сервере 30 (изменил owner)» — выбрать |
| Переименовать | нет | отправить | имя изменилось на сервере | **last-write-wins** по времени изменения | тихо, отметка «обновлено» |

TTL по типу команды: `relay` 120 с, `identify` 30 с, `reboot` 10 мин. Порядок: **push → pull** (иначе pull затрёт локальные изменения и появятся ложные конфликты); телеметрия из буфера устройства приходит out-of-order — вставка по `ts` с дедупликацией по PK `(device_id, metric, ts)`, графики строятся по `ts`, а не по порядку прихода. 6 unit-тестов, кодирующих таблицу, написать ДО реализации (самостоятельная часть практики 14).

Автомат outbox: `queued → sending → sent → confirmed | failed | expired`; `sending → queued` (устранимая ошибка: сеть, таймаут, 5xx, 429 — backoff 2^n·base с jitter, `next_attempt_at`, `attempts`, `last_error`); `sending → failed` (неустранимая: 400/403/404/409/422); любой → `expired` по `expires_at`; `queued → cancelled` (пользователь). Тексты статусов — из лекции 11: queued «Будет отправлено при появлении сети», sending «Отправка…», sent «Отправлено, ожидаем подтверждения», confirmed «Выполнено ✓», failed «Устройство сообщило об ошибке: …», expired «Устройство не ответило / команда просрочена» (НЕ «выполнено»).

### А3. Шаги (пункты силлабуса 1–14)

1. **Схема drift** `AppDatabase`: `devices`, `telemetry_cache`, `command_outbox`, `alerts`, `sync_state` (курсор, last_sync_at, last_error), `device_config` (desired/reported/base_version/conflict); `schemaVersion` + `MigrationStrategy` с шагами.
2. **Лимит кеша телеметрии:** ≤ 2000 точек на (устройство, метрика) и ≤ 7 дней; очистка после вставки пачки и в фоне; замер размера файла БД.
3. **Single source of truth:** UI читает `watch()` из drift; REST/WS/MQTT/BLE только пишут в drift (`LiveDeviceStore` заменить/обернуть). Источник истины — backend (+устройство для фактического состояния); drift — кеш.
4. **CommandOutbox** (`command_id`, `expires_at`, статус, `attempts`, `next_attempt_at`, `last_error`); кнопки управления в offline ставят в очередь.
5. **SyncEngine:** push outbox по порядку создания с классификацией ошибок → pull по курсору → разрешение конфликтов; мьютекс от параллельных запусков (типичная ошибка №5).
6. **Триггеры:** `connectivity_plus` (восстановление сети), `AppLifecycleState.resumed`, pull-to-refresh, `workmanager` раз в 15 мин (минимум Android) — с обоснованием интервала.
7. **Реальный интернет:** `GET /healthz` с таймаутом 3 с (через пиннингованный клиент); captive portal = сеть есть, `/healthz` не наш ответ/редирект/ошибка TLS → «Wi-Fi без интернета (вход в сеть?)».
8. **Offline UI:** постоянный баннер «Нет соединения — показаны сохранённые данные (обновлено X назад)»; кнопки активны с пометкой «будет отправлено при появлении сети»; экран **«Очередь»** с отменой.
9. **Статусы outbox** на карточке и в детали устройства.
10. **Конфликты:** 3 стратегии из таблицы; UI выбора для конфигурации (дополнить `device_config_screen.dart`, у неё уже есть `version`).
11. **Просроченные команды:** не отправлять, текст + «Повторить».
12. **Тесты** (advanced): unit ≥ 20 (все переходы outbox, backoff через `fake_async`, классификация ошибок, 4 кейса конфликтов, TTL, лимит кеша, порядок push/pull, дедупликация), widget ≥ 6 (баннер, статус в очереди, конфликт, пустая очередь, возраст данных, просрочка), integration ≥ 3 в `mobile/integration_test/` (offline-команда → sync; длительный offline с просрочкой; конфликт порога) — на эмуляторе против стенда; **тест миграции** v1 → текущая (drift `SchemaVerifier`/сохранённые схемы `drift_schemas/`). Покрытие домена ≥ 75 % (`flutter test --coverage`, `lcov`).
13. **Измерения** (в `docs/analysis/lab12-offline-performance.md`):
    - a) размер БД после 24 ч работы симулятора — честно: прогнать симулятор с ускорением или залить фикстурой ровно сутки потока (5 устройств × метрики × раз в 10 с), указать метод;
    - b) frame timings дашборда до/после `watch()` (`flutter run --profile`, DevTools / `flutter drive --profile` с `traceAction`);
    - c) батарея 2 ч fg + 2 ч bg до/после отключения WS в фоне — `adb shell dumpsys batterystats --reset` … `dumpsys batterystats`; на эмуляторе цифры условные — так и написать, телефон → `[ЗАПОЛНИТЬ]`;
    - d) время полной синхронизации после «6 ч offline + 20 команд» (сгенерировать состояние, засечь от восстановления сети до пустой очереди).
14. **Демо:** `adb shell cmd connectivity airplane-mode enable|disable` (на эмуляторе работает), `adb shell screenrecord /sdcard/lab12.mp4` → просмотр данных → 3 команды → сеть → синхронизация. Скриншоты + видео в `docs/lab12/`.

Команды `run.sh`: `offline-demo`, `sync-bench`, `lab12` (всё автоматическое). Отчёт — по шаблону из `CLAUDE.md`, «Ответы на вопросы защиты» — 10 вопросов:
1) почему локальная БД не источник истины; 2) автомат outbox, 403 и сетевая ошибка; 3) TTL «включить реле»; 4) почему push перед pull; 5) «локально выключил / расписание включило»; 6) нет сети vs Wi-Fi без интернета; 7) размер БД за сутки и ограничение; 8) батарея до/после; 9) тест backoff без ожидания (fake_async); 10) обновление со сменой схемы (миграции + тест).

**Готово, когда:** всё из А3 работает на стенде и эмуляторе, тесты зелёные (`flutter analyze`, `flutter test`, `integration_test`, backend pytest), отчёт с измеренными числами, `security_checks.py` и `prov-e2e` по-прежнему проходят.

---

## Б. Final Project — 14 документов (неделя 15)

**Статус 2026-12-20: все 14 документов готовы** (+ README, CHANGELOG, `docs/final/` — замеры и план защиты, каркасы research).
По ходу найдено и исправлено: cross-tenant auto-provisioning по MQTT (`MQTT_AUTO_PROVISION`), нет регистрации в backend
(`POST /auth/register`) и лимита входа (30/15 мин), чужой кеш после смены пользователя в приложении (T-24), флейк анти-replay provisioning, smoke без логина MQTT.
Осталось (не делается без пользователя): телефон для батареи/кадров (`[ЗАПОЛНИТЬ]`), research notes/paper review —
личная работа, проверка на чужой чистой машине. Git: публичный репозиторий github.com/Yrysbek03/mobile-iot (2026-12-20), секреты и SYLLABUS исключены до первого коммита, CI (GitHub Actions) зелёный: Flutter 346 + backend 57.

Правила: всё в `docs/` в Markdown, диаграммы — Mermaid; у каждого документа **дата, версия, автор**. Плюс `README.md` в корне: описание, стек, быстрый старт, ссылки на все 14. Большая часть материала уже есть в отчётах лаб — собирать оттуда, не выдумывать; чего нет — измерить или пометить `[ЗАПОЛНИТЬ]`.

| № | Документ / файл | Статус | Откуда брать |
|---|---|---|---|
| 1 | System Architecture — `docs/architecture/system.md` | **готово** | `structure.txt`, docker-compose, отчёты 4–11 (протоколы на каждой стрелке, границы развёртывания) |
| 2 | Mobile Architecture — `docs/architecture/mobile.md` | **готово** | `mobile/lib` (слои, entities, репозитории, DI-граф из `providers.dart`, дерево каталогов, карта навигации `app_router.dart`, обоснование Riverpod) + offline-sync |
| 3 | IoT Architecture — `docs/architecture/iot.md` | **готово** | симуляторы, GATT-профиль (Lab 8), жизненный цикл (Lab 10), энергорасчёт для батарейного датчика |
| 4 | DFD — `docs/architecture/dfd.md` | **готово** | уровни 0 и 1, границы доверия, формат/объём/частота каждого потока |
| 5 | Sequence Diagrams (≥ 6) — `docs/architecture/sequences.md` | **готово** | login+refresh (Lab 5), provisioning (`provisioning-sequence.md`), команда с ack (Lab 6), WS-подписка с реконнектом (Lab 7), push (Lab 11), offline-команда (Lab 12) |
| 6 | Database ER — `docs/architecture/database.md` | **готово** | миграции 0001–0005, индексы, hypertable/continuous aggregates (Lab 9), `EXPLAIN ANALYZE` двух запросов, retention |
| 7 | API — `docs/api/README.md` + `openapi.json` | **готово** | `curl localhost:8000/openapi.json`; модель ошибок `{"detail":{"code","message"}}`, версионирование `/api/v1`, идемпотентность `command_id`, rate limits, роли |
| 8 | MQTT Topics — `docs/architecture/mqtt-topics.md` | **готово** | `mosquitto/acl`, `app/mqtt.py`, симуляторы: путь, направление, QoS, retained, payload (JSON-схема), `provisioning/*` |
| 9 | Threat Model — `docs/security/threat-model.md` | **готово** | есть `lab11-report.md`, `masvs-l1.md`; нужно: DFD с границами доверия, **STRIDE ≥ 15 угроз**, оценка риска, контрмеры top-5, принятые риски |
| 10 | Tech Selection — `docs/decisions/tech-selection.md` | **готово** | матрицы (фреймворк, state management, live-транспорт, локальная БД) с весами + ADR (шаблон — силлабус §11.2, `grep -n "11.2 Матрица"`) |
| 11 | Performance — `docs/analysis/performance.md` | **готово** | замеры из отчётов (latency Lab 6–7, frame timings, API под нагрузкой Lab 4/9, provisioning Lab 10, push Lab 11, БД/батарея Lab 12) + расчёты E-1…E-4 (`grep -n "E-1" SYLLABUS.md`); добрать: cold/warm start, трафик за час, p50/p95/p99 по ≥ 30 замерам |
| 12 | Test Plan — `docs/testing/test-plan.md` | **готово** | инвентарь `mobile/test`, `integration_test`, `backend/tests`, e2e-скрипты; пирамида, моки, матрица «требование → тест», покрытие, непокрытое |
| 13 | Deployment Guide — `docs/deployment/README.md` | **готово** | `run.sh`, `.env.example`, миграции, `gen_lab11_certs.sh`, `firebase_setup.sh`, сборка APK, troubleshooting ≥ 8 (порт 1884, venv, build_runner `--force-jit`, Docker без volume, FCM stopped-state, …); проверить на «чистом» запуске |
| 14 | User Manual — `docs/user-manual.md` | **готово** | скриншоты из `docs/lab*/screenshots` (вход, добавление устройства, дашборд, управление, пороги, уведомления, состояния устройства, что делать при проблемах) |

Также требуются (не входят в 14): `docs/research/notes.md` (15 еженедельных заметок) и `docs/research/paper-review.md` — **это личная работа студента**: подготовить каркас и список статей недели из силлабуса (раздел 21), содержание не выдумывать — спросить пользователя.

Чек-лист предзащиты — силлабус, практика 15 (`grep -n "ПРАКТИКА 15"`, 30 пунктов): сверить в конце.

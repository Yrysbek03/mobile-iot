# 2. Mobile Application Architecture

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Flutter 3.32+ / Dart 3.8, Android (эмулятор `Pixel_8`, API 36). 134 файла Dart в `mobile/lib` (без
сгенерированных), 38 файлов тестов в `mobile/test` + 3 в `mobile/integration_test`.

## Слои и правило зависимостей

```mermaid
flowchart TB
  subgraph P["presentation (Flutter)"]
    S["Screens / Widgets<br/>DeviceListScreen, DeviceDetailScreen, QueueScreen…"]
    C["Controllers (StateNotifier / Provider)<br/>CommandController, AuthController, ProvisioningController"]
  end
  subgraph D["domain (чистый Dart)"]
    E["Entities (freezed)<br/>Device, TelemetryPoint, DeviceCommand, Alert, User"]
    R["Интерфейсы<br/>DeviceRepository, RealtimeSource, CommandGateway,<br/>AuthRepository, ProvisioningApi, SyncRemote, SyncLocal, BleService"]
    B["Бизнес-правила<br/>outbox.dart (автомат), conflicts.dart, sync_errors.dart (RetryPolicy),<br/>hysteresis, ewma, series_math, fragmenter, gatt_codec"]
  end
  subgraph DA["data (dio, drift, mqtt_client, flutter_blue_plus…)"]
    RI["DeviceRepositoryImpl, BleLocalDeviceRepository, MockDeviceRepository"]
    DS["DataSources: DeviceRemoteDataSource (REST), WsRealtimeSource,<br/>MqttTelemetrySource, BleTelemetrySource, SyncApi"]
    LS["Local: AppDatabase (drift), DriftDeviceStore, OutboxStore,<br/>TelemetryCacheStore, TokenStore (secure storage)"]
    EN["SyncEngine, NetworkMonitor, SyncTriggers"]
  end
  S --> C --> R
  C --> E
  RI -. implements .-> R
  DS -. implements .-> R
  RI --> DS
  RI --> LS
  EN --> LS
  EN --> DS
```

Зависимости смотрят внутрь: `domain` не импортирует `flutter`, `dio`, `drift` — проверяется
`scripts/check_domain_purity.sh` («✔ domain-слой чистый») и `grep -rln "package:(flutter|dio|drift)/" lib/domain lib/features/*/domain`
(пусто; единственный внешний импорт — `freezed_annotation`). Отдельных классов `UseCase` нет — осознанно:
бизнес-правила оформлены как чистые классы/функции домена (`canTransition`/`OutboxEntry`, `commandTtl`,
`configConflicts`, `nameWins`, `classifyOutboxError`, `HysteresisThreshold`, `EwmaAnomalyDetector`), контроллеры вызывают репозиторий и эти правила напрямую; лишний слой
«UseCase = один вызов репозитория» не добавлял бы проверяемой логики.

## Структура каталогов (feature-first)

```
mobile/lib/
  main.dart                    точка входа: Firebase, workmanager, ProviderScope
  domain/                      общие сущности: entities/ (Device, TelemetryPoint, DeviceCommand, Alert), telemetry/ (парсер)
  core/
    config/env.dart            --dart-define: API_BASE_URL, REALTIME (mock|rest|mqtt|ws), MQTT_*, KEEP_REALTIME_IN_BG
    db/app_database.dart       AppDatabase (drift) v2: devices, telemetry_cache, command_outbox, sync_state, device_config, received_alerts
    di/providers.dart          весь DI-граф (Riverpod)
    network/                   dio: auth_interceptor (refresh), RetryInterceptor, CircuitBreaker, backoff, api_error_mapper
    security/                  pins.dart (генерируется), tls_pinning.dart, secure storage
    router/app_router.dart     go_router + redirect по состоянию авторизации
    streams/ pipeline/ rules/  throttle, dedupe, gap_detector, moving_window; hysteresis, ewma
    theme/ widgets/ metrics/   тема M3, общие виджеты, LatencyRecorder
  features/
    auth/          data · domain · presentation   вход, refresh, сессии, биометрия
    devices/       data(datasources, dto, mappers, repositories_impl) · domain(entities, repositories) · presentation(controllers, screens, widgets)
    analytics/     графики по агрегатам, LTTB, CSV (Lab 9), кеш рядов drift
    ble/           GATT-профиль, кодек, фрагментатор, AES-GCM-конверт, FSM связи (Lab 8)
    provisioning/  QR, BleProvisioner, claim, desired/reported (Lab 10)
    notifications/ FCM, каналы, локальная история алертов (Lab 11)
    sync/          outbox, SyncEngine, NetworkMonitor, баннер, экран «Очередь» (Lab 12)
    settings/      настройки, диагностика (трафик, latency)
```

## Entities

| Entity | Поля (главные) | Файл |
|---|---|---|
| `Device` | id (= device_key), name, room, online, relay, lastSeen, readings (`MetricReading`), source (cloud/ble), outbox-статус | `features/devices/domain/entities/entities.dart`, `domain/entities/device.dart` |
| `TelemetryPoint` | deviceId, metric, value, unit, ts | `domain/entities/telemetry_point.dart` |
| `DeviceCommand` / `CommandUpdate` | commandId (UUID клиента), deviceId, type, params, ttl; фазы idle→sending→sent→acked/failed/timeout, queued/expired | `domain/entities/device_command.dart` |
| `Alert` / `AppAlert` | id, type (threshold/offline/anomaly/critical), level, title, body, deviceId, ts | `domain/entities/alert.dart`, `features/notifications/domain/app_alert.dart` |
| `User`, `SessionInfo` | id, email, role, tenant | `features/auth/domain/auth_entities.dart` |
| `OutboxEntry` | commandId, status (queued/sending/sent/confirmed/failed/expired/cancelled), attempts, nextAttemptAt, expiresAt, lastError | `features/sync/domain/outbox.dart` |
| `DeviceConfigState` | desired, reported, version, состояние synced/applying/rejected/queued | `features/provisioning/domain/device_config.dart` |

## Интерфейсы репозиториев и источников

| Интерфейс | Методы | Реализации |
|---|---|---|
| `DeviceRepository` | `watchDevices()`, `watchDevice(id)`, `watchTelemetry(id)`, `refresh()`, `getTelemetry(query)`, `sendCommand(cmd) → Stream<CommandUpdate>`, `get/saveSettings` | `DeviceRepositoryImpl` (REST + drift + outbox), `BleLocalDeviceRepository`, `MockDeviceRepository` |
| `RealtimeSource` | `events`, `status`, `setInterest(ids)`, `start/stop/dispose` | `WsRealtimeSource`, `MqttTelemetrySource`, `BleTelemetrySource`, `MockRealtimeSource` |
| `CommandGateway` | `send(cmd) → Stream<CommandUpdate>` | `RestCommandGateway`, MQTT, BLE |
| `AuthRepository` | login, refresh, logout, logoutAll, restoreSession, me | REST |
| `ProvisioningApi` | claim, getConfig, patchConfig, unclaim | REST, Mock |
| `SyncRemote` / `SyncLocal` | push команды, pull `/sync?cursor=`; применить изменения, курсор | `SyncApi`; `DriftSyncLocal` |
| `BleService` / `BleConnection` | scan (только с фильтром UUID), connect, discover, read/write/notify | flutter_blue_plus, `FakeBleService` (тесты и TCP-мост к Python-периферии) |

Смена транспорта (Lab 4 → 6 → 7 → 8) меняет **0 файлов** в `presentation` и `domain` и одну точку выбора в
`core/di/providers.dart` (`realtimeSourceProvider`, `deviceRepositoryProvider`); golden-тесты карточки не
менялись (`docs/lab04/report.md`, `docs/lab08/report.md`).

## DI-граф (Riverpod, `core/di/providers.dart`)

```mermaid
flowchart LR
  env["Env (--dart-define)"] --> pin["pinningProvider"]
  ss["secureStorageProvider"] --> ts["tokenStoreProvider"]
  pin --> adio["authDioProvider"] --> ar["authRepositoryProvider"] --> ac["authControllerProvider"] --> cu["currentUserProvider"]
  ts --> ar
  pin --> dio["apiDioProvider<br/>auth + retry + circuit breaker"]
  cb["circuitBreakerProvider"] --> dio
  ts --> dio
  dio --> rem["deviceRemoteProvider"]
  cu --> rt["realtimeSourceProvider<br/>ws | mqtt | ble | mock"]
  rem --> rt
  vis["visibilityRegistryProvider"] --> rt
  db["appDatabaseProvider (drift)"] --> store["cloudDeviceStoreProvider"]
  db --> ob["outboxStoreProvider"]
  db --> sl["syncLocalProvider"]
  dio --> se["syncEngineProvider"]
  ob --> se
  sl --> se
  rem --> repo["remoteDeviceRepositoryProvider"]
  store --> repo
  se --> repo
  rt --> repo
  repo --> dr["deviceRepositoryProvider"]
  ble["bleLocalDeviceRepositoryProvider"] --> dr
  dr --> ui["экраны"]
```

В тестах любой узел подменяется `ProviderScope(overrides: […])` — так widget-тесты подставляют
`MockDeviceRepository`, `FakeBleService`, in-memory drift (`NativeDatabase.memory()`), `fake_async`-часы.

## Карта навигации (`core/router/app_router.dart`)

```mermaid
flowchart TB
  splash["/splash"] --> login["/login"]
  login --> register["/register"]
  login --> shell
  subgraph shell["StatefulShellRoute (3 вкладки + баннер офлайна)"]
    devices["/devices — список"]
    events["/events — события"]
    settings["/settings"]
  end
  devices --> add["/devices/add — QR + BLE provisioning"]
  devices --> det["/devices/:id — деталь, команды"]
  det --> dset["/devices/:id/settings — пороги, desired/reported, конфликт"]
  det --> hist["/devices/:id/history"]
  det --> an["/devices/:id/analytics — графики 1ч/24ч/7д/30д"]
  settings --> diag["/settings/diagnostics"]
  settings --> sess["/settings/sessions"]
  settings --> bles["/settings/ble — «Локально»"]
  settings --> notif["/settings/notifications"]
  settings --> queue["/settings/queue — Очередь outbox"]
```

Deep links: `myiot://device/<id>` и `/devices/<device_key>` из push (`/device/:id`, `/:id` → redirect).
`redirect` не пускает в защищённые маршруты без сессии; при офлайн-старте сессия восстанавливается из
сохранённого профиля (`restoreSession` без сети не разлогинивает).

## Управление состоянием: Riverpod

| Состояние | Где живёт | Чем выражено |
|---|---|---|
| Серверные данные (устройства, команды, алерты) | drift (`AppDatabase`) | `watch()` → `StreamProvider`; UI никогда не читает сеть напрямую |
| Live-телеметрия | `RealtimeSource` → `DriftDeviceStore` | throttle 4 Гц, подписка по видимости |
| Сессия | `AuthController` (`StateNotifier<AuthState>`) + secure storage | redirect роутера |
| Состояние команды | `CommandController` (на кнопку) + outbox в drift | фазы и тексты из лекции 11 |
| Сеть | `NetworkMonitor` (connectivity_plus + `/healthz`) | баннер «Нет соединения / Wi-Fi без интернета» |
| Настройки UI | `SharedPreferences` (`AppPrefs`) | тема, режим транспорта |

**Почему Riverpod** (матрица — `docs/decisions/tech-selection.md`, ADR-002): провайдеры не зависят от
`BuildContext`, поэтому тот же граф используют background-изолят workmanager и FCM; зависимости объявлены
явно и проверяются компилятором; `overrides` дают полную подмену в тестах без get_it; `autoDispose`
закрывает WS/MQTT при уходе с экрана. BLoC даёт то же, но вдвое больше кода на поток событий; `setState`/Provider
не решают DI.

## Offline и синхронизация

Подробно — `docs/architecture/offline-sync.md`. Кратко: UI читает только drift; REST/WS/MQTT/BLE пишут в
drift; команды без сети — в `command_outbox` (TTL по типу: relay 120 с, identify 30 с, reboot 10 мин);
`SyncEngine` = мьютекс + push outbox по порядку → pull `/api/v1/sync?cursor=` → конфликты (server-authoritative
для команд, version-based для порогов, LWW для имени). Триггеры: возврат сети (`connectivity_plus` +
`/healthz` 3 с), `resumed`, pull-to-refresh, workmanager 15 мин.

## Жизненный цикл и фон

`RealtimeLifecycleBinder` (`lib/app.dart`): `paused` → WS/MQTT/BLE закрываются (сборка `KEEP_REALTIME_IN_BG=true` — только
для замера батареи «до»), `resumed` → переподключение + catch-up по `since` + `sync()`. События в фоне —
только через FCM (background-изолят пишет в тот же `alerts.sqlite`, WAL + `busy_timeout`).

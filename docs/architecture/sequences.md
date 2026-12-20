# 5. Sequence Diagrams

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Шесть сценариев из силлабуса. Имена классов и эндпоинтов — как в коде; числа — измерены (ссылка на файл).

## 1. Вход и прозрачный refresh (Lab 5)

```mermaid
sequenceDiagram
  autonumber
  actor U as Пользователь
  participant UI as LoginScreen / AuthController
  participant I as AuthInterceptor (dio)
  participant TS as TokenStore (Keystore)
  participant API as Backend /api/v1/auth
  participant R as Redis (семьи refresh)

  U->>UI: email + пароль
  UI->>API: POST /auth/login (HTTPS, SPKI-пин)
  API->>API: argon2 verify
  API->>R: новая семья fam, jti_1
  API-->>UI: 200 {access (15 мин), refresh (30 дн, fam, jti_1), user}
  UI->>TS: сохранить токены + профиль (для офлайн-старта)
  Note over UI,API: … через 15 мин access истёк …
  par три запроса одновременно
    UI->>I: GET /devices
    UI->>I: GET /alerts
    UI->>I: GET /sync
  end
  I->>API: запросы с истёкшим access
  API-->>I: 401 ×3
  I->>I: refreshOnce(): один Completer на всех (нет «стада»)
  I->>API: POST /auth/refresh {refresh jti_1}
  API->>R: Lua: jti совпал → jti_2 (ротация)
  API-->>I: 200 {access', refresh jti_2}
  I->>TS: сохранить
  I->>API: повтор 3 запросов с access' (флаг auth_retried — не больше одного раза)
  API-->>UI: 200 ×3
  Note over API,R: Повтор старого refresh jti_1 (украден) → reuse detected →<br/>семья отозвана, 401 обоим — вход заново
  alt refresh отклонён
    I->>UI: onSessionExpired → logout, redirect /login
  end
```

Доказательства: `docs/lab05/refresh-flow.txt`, тест «три параллельных 401 → один refresh» (`test/auth`).

## 2. Provisioning с ошибками (Lab 10)

Полная диаграмма happy path и таблица 10 ошибок — `provisioning-sequence.md`. Здесь — ветвления.

```mermaid
sequenceDiagram
  autonumber
  actor U as Пользователь
  participant A as Приложение (ProvisioningController)
  participant D as Устройство (BLE)
  participant B as Брокер
  participant S as Backend

  U->>A: QR MIOT:1|device_id|claim_secret|model|crc8
  A->>A: CRC-8, версия (без сети)
  U->>A: SSID + пароль
  A->>D: скан по UUID ≤ 20 с
  alt не найдено
    A-->>U: «За 20 секунд устройство не появилось рядом…» [Повторить]
  end
  A->>D: connect ≤ 10 с × 3, WiFiProvision AES-GCM {ssid, psk, pop}, counter строго растёт
  alt неверный пароль
    D-->>A: e:auth_failed
    A-->>U: «Пароль Wi-Fi не подошёл» [Изменить Wi-Fi]
    U->>A: новый пароль
    A->>D: WiFiProvision (counter+1 — не e:replay, даже в ту же секунду)
  else сеть 5 ГГц
    D-->>A: e:ap_not_found → «Устройство работает только в 2.4 ГГц»
  else нет интернета
    D-->>A: wifi_ok → e:no_internet
  end
  D-->>A: mqtt_ok
  D->>B: provisioning/{id}/hello {pop}
  B->>S: pop_hash, pop_seen_at
  loop каждые 3 с, окно 90 с
    A->>S: POST /devices/claim {device_id, claim_secret, pop}
    alt hello ещё не дошёл
      S-->>A: 409 device_offline (повтор только claim, Wi-Fi не заново)
    else чужой аккаунт
      S-->>A: 409 already_claimed → инструкция по сбросу
    else код истёк
      S-->>A: 410 claim_expired
    else перебор
      S-->>A: 429 + Retry-After
    else успех
      S->>S: owner, state=active, ротация секрета, аудит
      S->>B: assign (retained), config/desired v1
      S-->>A: 201 {device}
    end
  end
```

Измерено (`docs/lab10/e2e.txt`, `app-e2e.txt`, 2026-12-20): полный цикл кодом приложения, n = 5 — медиана
**1,60 с** (1,57–1,64), из них 1,5 с — заданная задержка Wi-Fi симулятора; все 26 сценариев PASS.

## 3. Команда с подтверждением (Lab 6, Lab 11)

```mermaid
sequenceDiagram
  autonumber
  actor U as Пользователь
  participant C as CommandController
  participant API as Backend REST
  participant DB as PostgreSQL
  participant M as MQTT-мост
  participant B as Брокер
  participant D as Устройство
  participant WS as WS-хаб

  U->>C: «Включить реле»
  C->>C: command_id = UUIDv4, фаза sending
  C->>API: POST /devices/dev-000/commands {command_id, type: relay, params, ttl_sec: 120, client_ts, expires_at}
  API->>API: тенант (BOLA) · client_ts ±5 мин · ≤ 30/мин · expires_at не прошёл
  API->>DB: INSERT commands (status pending), повтор того же command_id → тот же ответ, другой body → 409 command_replay
  API->>M: Outbound commands/req
  API-->>C: 202 {status: pending}
  C-->>U: «Отправлено, ожидаем подтверждения»
  M->>B: tenants/t1/devices/dev-000/commands/req (QoS 1)
  B->>D: доставка
  D->>D: исполнить (≈ 150 мс), запомнить command_id (повтор QoS 1 не исполняется)
  D->>B: commands/res {command_id, result: ok, state}
  D->>B: status {relay: true} (retained)
  B->>M: res
  M->>DB: UPDATE commands SET status=acked, acked_at
  B->>M: status → WS-хаб
  M->>WS: telemetry/status событие
  WS-->>C: status relay=true (или poll GET /commands/{id})
  C-->>U: «Выполнено ✓»
  alt нет ack за 15 с после sent
    C-->>U: «Устройство не ответило» (НЕ «выполнено»), [Повторить]
  end
```

Измерено (`docs/final/bench-cmd-ack.txt`, 2026-12-20): команда → ack через MQTT, n = 30 — p50 **157,3 мс**,
p95 158,4 мс, p99 162,2 мс (из них ≈ 150 мс — исполнение на устройстве).

## 4. Real-time подписка с переподключением (Lab 7)

```mermaid
sequenceDiagram
  autonumber
  participant V as VisibilityRegistry (видимые карточки)
  participant S as WsRealtimeSource
  participant H as WS-хаб backend
  participant R as Redis pub/sub
  participant API as REST

  S->>H: WSS /ws/telemetry (через Caddy, пиннингованный клиент)
  S->>H: {"op":"auth","token":access} (≤ 5 с, токен не в URL — не попадёт в логи прокси)
  V->>S: setInterest([dev-000, dev-001])
  S->>H: {"op":"subscribe","device_ids":[…]}
  H->>H: только устройства своего тенанта, ≤ 50
  H-->>S: {"type":"subscribed","device_ids":[…],"rejected":[…]}
  R-->>H: telemetry:dev-000
  H-->>S: {"type":"telemetry",…,"server_ts"}
  S->>S: throttle 4 Гц, dedupe (device, metric, ts) → drift
  H-->>S: ping каждые 20 с
  Note over S,H: обрыв сети / рестарт backend
  S->>S: нет данных 45 с или close → reconnecting
  loop backoff 1, 2, 4 … ≤ 30 с + jitter
    S->>H: reconnect + auth + subscribe
  end
  S->>API: catch-up GET /devices/{id}/telemetry?since=<последний ts> (≤ 1000)
  API-->>S: пропущенные точки → вставка по ts, дубли отброшены
  Note over S: после N неудач — polling REST раз в 30 с (деградация, индикатор «reconnecting/offline»)
  V->>S: карточка ушла с экрана → {"op":"unsubscribe"}
```

Измерено (`docs/final/bench-ws.txt`, 2026-12-20): 100 одновременных WS-клиентов × 60 с, доставка backend → клиент,
n = 12 000 — p50 **5,5 мс**, p95 11,2 мс, p99 18,3 мс; 0 ошибок подключения. Fan-out через второй инстанс:
`docs/lab07/fanout.txt` (p50 10,5 мс).

## 5. Push-уведомление от события до экрана (Lab 11)

```mermaid
sequenceDiagram
  autonumber
  participant D as Устройство
  participant M as MQTT-мост
  participant RE as Rule engine (app/rules.py)
  participant DB as PostgreSQL alerts
  participant P as app/push.py
  participant F as FCM
  participant OS as Android
  participant BG as Background-изолят
  participant A as Приложение

  D->>M: telemetry temperature 31.2 (порог 30)
  M->>RE: on_points
  RE->>RE: гистерезис 0,5 °C · delay_on 30 с · cooldown 10 мин · dedup_key
  RE->>DB: INSERT alert (или count+1 у активного)
  RE->>P: push(user tokens, канал threshold_warning, notification_id, route=/devices/dev-000)
  P->>F: FCM HTTP v1 (data + notification)
  alt токен невалиден (UNREGISTERED)
    F-->>P: 404 → токен удалён
  end
  F->>OS: доставка
  alt foreground
    OS->>A: onMessage → in-app баннер + запись в «События»
  else background / terminated
    OS->>OS: системное уведомление (канал, importance)
    OS->>BG: onBackgroundMessage → запись в alerts.sqlite (WAL)
  end
  OS->>A: тап → deep link /devices/dev-000 (повтор за 3 с подавлен)
  A->>A: POST /alerts/{id}/ack (подтвердить)
  Note over RE,P: авария без ack → эскалация тем же notification_id (заменяет, не копит)
```

Измерено (`docs/lab11/push-matrix.txt`): 4 типа × 3 состояния = 12/12 доставлено; задержка backend → обработчик
0,1–4,1 с (обычно 0,5–2,5 с). Дребезг у порога: 116 → 5,3 push за 4 ч (`debounce.txt`).

## 6. Офлайн-команда и синхронизация (Lab 12)

```mermaid
sequenceDiagram
  autonumber
  actor U as Пользователь
  participant UI as Карточка / «Очередь»
  participant O as OutboxStore (drift)
  participant N as NetworkMonitor
  participant E as SyncEngine (мьютекс)
  participant API as Backend
  participant D as Устройство

  Note over N: Airplane Mode: connectivity none / /healthz не отвечает
  UI-->>U: баннер «Нет соединения — показаны сохранённые данные (обновлено X назад)»
  U->>UI: «Включить реле»
  UI->>O: INSERT outbox {command_id, created_at, expires_at = +120 с, queued}
  UI-->>U: «Будет отправлено при появлении сети» · «Очередь: 1»
  Note over N: сеть вернулась
  N->>N: connectivity_plus → GET /healthz ≤ 3 с (пиннинг, иначе «Wi-Fi без интернета»)
  N->>E: sync(now: true) + закрыть circuit breaker
  E->>O: следующая queued по created_at
  alt expires_at прошёл
    E->>O: expired (на сервер не отправляется)
    UI-->>U: «Команда просрочена и не была выполнена» [Повторить]
  else свежая
    E->>API: POST /commands {command_id, client_ts = сейчас, created_at, expires_at}
    alt 2xx
      API-->>E: 202 → sent
    else сеть / таймаут / 5xx / 429
      E->>O: queued, attempts+1, next_attempt_at = 2^n·base + jitter (Retry-After)
    else 400/403/404/409/422
      E->>O: failed + текст
    else 410 expired
      E->>O: expired
    end
  end
  E->>API: PULL GET /sync?cursor=… (после push — иначе ложные конфликты)
  API-->>E: devices / commands (acked) / alerts + новый курсор
  E->>O: sent → confirmed по статусу команды с сервера
  D-->>API: ack (через MQTT)
  UI-->>U: «Выполнено ✓», очередь пуста, баннер скрыт
```

Измерено (`docs/lab12/offline-demo.txt`, `sync-bench.txt`): 3 офлайн-команды → «Выполнено ✓» за 12,2 с после
включения сети; «6 ч офлайн + 20 команд» → пустая очередь за медиану 5,1 с (5 повторов); 10 просроченных
не отправлены. Integration-тест «сеть → confirmed» — 3,8 с (`integration-tests.txt`).

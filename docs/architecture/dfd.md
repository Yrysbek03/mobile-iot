# 4. Data Flow Diagram

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Обозначения: прямоугольник — внешняя сущность, скруглённый — процесс, цилиндр — хранилище, пунктирная
рамка — граница доверия (TB). Объёмы — измерены на стенде 2026-12-20 (5 устройств `env`, интервал 10 с,
тенант t1 с 51 устройством после тестов provisioning), если не сказано «расчёт».

## Уровень 0 (контекст)

```mermaid
flowchart LR
  U["Пользователь"]
  DEV["IoT-устройства"]
  FAC["Завод (выпуск устройств)"]
  FCM["FCM (Google)"]
  SYS(("Система Mobile IoT<br/>приложение + backend"))
  U -- "учётные данные, команды, пороги, QR, Wi-Fi" --> SYS
  SYS -- "дашборд, графики, статусы команд, уведомления" --> U
  DEV -- "телеметрия, статус, ack команд, reported-конфигурация" --> SYS
  SYS -- "команды, desired-конфигурация, назначение тенанта" --> DEV
  FAC -- "device_id, claim_secret (X-Factory-Token)" --> SYS
  SYS -- "push-сообщение" --> FCM
  FCM -- "уведомление" --> U
```

## Уровень 1

```mermaid
flowchart LR
  subgraph TB1["TB1: телефон (недоверенная среда, у пользователя)"]
    UI(["1. UI + контроллеры"])
    SYNC(["2. SyncEngine / outbox"])
    BLEP(["3. BLE provisioning / локальный режим"])
    LDB[("D1 drift: кеш, outbox, алерты")]
    KS[("D2 Keystore: токены, профиль")]
  end
  subgraph TB2["TB2: периметр сервера (TLS)"]
    TLS(["4. Caddy: TLS-терминация"])
  end
  subgraph TB3["TB3: docker-сеть backend (доверенная)"]
    API(["5. REST API + авторизация (JWT, тенант)"])
    WS(["6. WS-хаб (подписка по видимости)"])
    ING(["7. MQTT-мост: ingest, ack, hello"])
    RULE(["8. Rule engine + push"])
    PG[("D3 PostgreSQL/Timescale")]
    RD[("D4 Redis")]
  end
  subgraph TB4["TB4: брокер (ACL на каждый топик)"]
    MQ(["9. Mosquitto"])
  end
  subgraph TB5["TB5: устройство (физически доступно злоумышленнику)"]
    DEV["Устройство"]
  end
  FCM["FCM"]

  UI <--> LDB
  UI <--> KS
  UI --> SYNC
  SYNC <-- "F1 HTTPS REST" --> TLS
  UI <-- "F2 WSS live" --> TLS
  TLS <--> API
  TLS <--> WS
  API <--> PG
  API <--> RD
  WS <-- "F7 pub/sub telemetry:*" --> RD
  DEV -- "F3 MQTT telemetry/status" --> MQ
  MQ -- "F4 commands/req, config/desired" --> DEV
  MQ <-- "F5 MQTT tenants/#" --> ING
  ING --> PG
  ING --> RD
  ING --> RULE
  RULE --> PG
  RULE -- "F6 FCM HTTP v1" --> FCM
  FCM -- "F6' push" --> UI
  BLEP <-- "F8 BLE GATT (AES-GCM)" --> DEV
  API -- "команды" --> ING
```

## Потоки: формат, объём, частота

| Поток | Откуда → куда | Формат | Объём (измерено / расчёт) | Частота | Защита |
|---|---|---|---|---|---|
| F1a вход | приложение → `POST /auth/login` | JSON `{email,password}` → пара JWT | ответ 787 Б | при входе; refresh раз в ≤ 15 мин | TLS 1.2/1.3 + SPKI-пин, argon2 на сервере |
| F1b список | `GET /api/v1/devices` | JSON `{items,total}` | 19,3 КБ для 51 устройства (≈ 380 Б/устройство) | pull-to-refresh, запуск | JWT, фильтр по `tenant_id` |
| F1c sync | `GET /api/v1/sync?cursor=` | JSON `{devices,commands,alerts,cursor,has_more,full}` | полная первая страница 189,5 КБ (51 + 200 + 134 записи); инкремент — только изменения | возврат сети, resumed, workmanager 15 мин | JWT, тенант, keyset-курсор |
| F1d команда | `POST /devices/{id}/commands` | JSON `{command_id,type,params,ttl_sec,client_ts,created_at,expires_at}` | ≈ 250 Б | по действию; ≤ 30/мин/устройство | идемпотентность `command_id`, свежесть `client_ts` ±5 мин, 410 после `expires_at` |
| F2 live | WS `/ws/telemetry` → приложение | JSON `{"type":"telemetry",device_id,metric,value,unit,ts,server_ts}` | 363 Б/с на клиента при подписке на 5 устройств (2 177 000 Б / 100 клиентов / 60 с) ≈ **1,3 МБ/ч** | 2 сообщения/с (5 устр. × 4 метрики / 10 с) + ping 20 с | WSS, токен первым сообщением, подписка только на свои устройства (≤ 50) |
| F3 телеметрия | устройство → брокер | JSON на метрику, ≈ 113 Б payload + 36 Б топик | 2 сообщения/с ≈ 300 Б/с ≈ 1,1 МБ/ч на 5 устройств | раз в 10 с на метрику | логин/ACL `%u` или mTLS (CN) |
| F3' статус | устройство → брокер | `{"online","relay","ts"}`, retained, LWT | ≈ 70 Б | при смене + после команды | ACL |
| F4 команды | брокер → устройство | `{command_id,type,params,ttl_sec,ts}` QoS 1 | ≈ 150 Б | по действию | ACL: устройство читает только свои `commands/req` |
| F5 ingest | брокер → backend | то же, весь тенант | 2 сообщения/с → 2 строки/с в `telemetry` (172 800 строк/сут) | непрерывно | `backend` — единственный с `read tenants/#` |
| F6 push | backend → FCM → приложение | data + notification, `route`, `notification_id` | < 1 КБ | по событию, cooldown 10 мин, ≈ 1,3 push/ч при дребезге (Lab 11) | сервисный ключ Firebase вне образа |
| F7 fan-out | ingest → Redis → WS-хабы | канал `telemetry:{device_id}` | = F5 | непрерывно | только внутри docker-сети |
| F8 BLE | приложение ↔ устройство | конверт AES-256-GCM, кадры по MTU | Wi-Fi + pop: 101–106 Б = 6 кадров при MTU 23 | при настройке; команды в режиме «Локально» | ключ из `claim_secret`, счётчик против replay |
| F9 выпуск | завод → `POST /factory/devices` | JSON → `{device_id, claim_secret, qr}` | ≈ 300 Б | при производстве | `X-Factory-Token` (в production — mTLS завода) |

## Границы доверия

| Граница | Что пересекает | Почему граница | Что проверяется на ней |
|---|---|---|---|
| TB1 → TB2 | F1, F2 | телефон и сеть недоверенные (MITM, root) | TLS + SPKI-пин (основной и запасной), JWT |
| TB2 → TB3 | весь API | после TLS-терминации | авторизация по `user.tenant_id` в каждом запросе (BOLA), rate limit, валидация pydantic |
| TB5 → TB4 | F3 | устройство физически доступно (извлечение учётки) | ACL по `%u`/`%c`, per-device учётные данные / сертификаты; подделка телеметрии от чужого имени отбрасывается (`docs/lab06/acl.txt`) |
| TB4 → TB3 | F5 | брокер — отдельный сервис | backend проверяет, что `device_key` из топика принадлежит тенанту из топика |
| TB1 ↔ TB5 | F8 | эфир BLE прослушивается | шифрование на уровне приложения, proof-of-presence (pop) при claim |
| TB3 → FCM | F6 | внешний сервис | в push нет секретов и лишних персональных данных: только тип, устройство, значение, маршрут |

Эта же диаграмма с угрозами по STRIDE — в `docs/security/threat-model.md`.

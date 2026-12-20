# 3. IoT Architecture

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Физического железа (ESP32) в проекте нет: курс допускает software-only путь (силлабус п. 31.6), устройства —
процессы на Python с тем же протоколом, что был бы у прошивки. Ниже описано и то, что реализовано, и целевое
железо, под которое сделан протокол (выделено «целевое»).

## Устройства

| Устройство | Реализация | Датчики (метрика, единица) | Актуаторы | Канал | Идентичность |
|---|---|---|---|---|---|
| Климатический датчик (профиль `env`), `dev-000…004` | `simulator/iot_simulator.py` (контейнер `miot-simulator`) | temperature (°C), humidity (%), pressure (hPa), light (lux) | реле (нагреватель: включённое реле +6 °C к температуре) | MQTT, интервал 10 с | логин MQTT / CN сертификата = `device_key` |
| Устройство Lab 6 `lab-dev-1` | `simulator/lab_device.py` | то же | реле | MQTT с LWT, keepalive 10 с | логин = device_key |
| Устройство с provisioning `p-xxxx` | `simulator/provisionable_device.py` | temperature, humidity | — | BLE (настройка) → MQTT | `device_id` + `claim_secret` с QR |
| BLE-датчик | `simulator/ble_peripheral.py` (TCP-мост :8766 или настоящий BLE через bleak) | temperature, humidity (notify), battery (read) | реле через Command-характеристику | BLE GATT | серийный номер из Device Information (не MAC) |

Симулятор поддерживает и другие профили (`soil`, `motion` с батареей, `power`) и режим отказов `--chaos`
(битые пакеты 0,4 %, дубли 0,8 %, «залипший» датчик, аномалии) — на них проверены дедупликация и обработка
битого payload в приложении и backend.

**Целевое железо:** ESP32-C3 (Wi-Fi + BLE 5), SHT31 (T/RH, I²C), BMP280 (давление), BH1750 (освещённость),
реле 5 В через оптопару; батарейная версия — Li-ion 18650 2000 мА·ч + LDO с малым током покоя.

## Схема питания (целевая)

| Вариант | Питание | Режим связи | Где применимо |
|---|---|---|---|
| Сетевой датчик с реле | 230 В → 5 В AC/DC, LDO 3,3 В | Wi-Fi постоянно, MQTT с keepalive | управление нагревателем (реле требует сети в любом случае) |
| Батарейный датчик | 18650, 2000 мА·ч, LDO 3,3 В (Iq ≈ 1 мкА) | deep sleep + пачки по Wi-Fi или BLE-advertising | датчик без актуатора |

## GATT-профиль (Lab 8, `features/ble/domain/gatt_profile.dart`)

| Сервис | Характеристика | Свойства | Формат |
|---|---|---|---|
| Environmental Sensing 0x181A | Temperature 0x2A6E | read, notify | sint16 LE, ×0,01 °C; 0x8000 = нет данных |
| | Humidity 0x2A6F | read, notify | uint16 LE, ×0,01 %; 0xFFFF = нет данных |
| Battery 0x180F | Battery Level 0x2A19 | read | uint8, % |
| Device Information 0x180A | Manufacturer, Model, Serial, Firmware | read | UTF-8 |
| Команды `6e400001-…` | Command | write | JSON в конверте AES-256-GCM, кадры под MTU |
| | Result | notify | ответ в конверте |
| Provisioning (Lab 10) | WiFiProvision / ProvStatus | write / notify | конверт с `{ssid, psk, pop}`; статусы ≤ 20 байт |

Конверт: `0x01 ‖ counter (uint32 LE) ‖ AES-GCM(ct+tag)`, nonce и AAD включают направление и счётчик —
повтор кадра отклоняется (`e:replay`), «отражение» ответа как команды невозможно, открытый текст устройство с
ключом не принимает. Ключ provisioning = `HKDF-SHA256(claim_secret, salt=device_id, info="miot-prov-v1")`.

## Жизненный цикл устройства (Lab 10)

```mermaid
stateDiagram-v2
  [*] --> manufactured: POST /factory/devices<br/>(секрет + QR, срок кода)
  manufactured --> setup: питание, BLE advertising PROV_SERVICE
  setup --> connecting: Wi-Fi + pop по BLE (AES-GCM)
  connecting --> setup: e:auth_failed / e:ap_not_found / e:no_internet
  connecting --> online_unclaimed: MQTT, provisioning/{id}/hello(pop)
  online_unclaimed --> active: POST /devices/claim (секрет + pop)<br/>ротация секрета, assign, config/desired
  active --> active: telemetry / commands / config desired→reported
  active --> offline: LWT «offline» (keepalive×1,5)
  offline --> active: переподключение, retained status online
  active --> manufactured: DELETE /devices/{id}/claim (unclaim)<br/>или factory reset (новый код)
  manufactured --> expired: срок claim_secret истёк → 410
```

В БД это поле `devices.state` (`unclaimed` / `active`) + `claim_expires_at`, `claimed_at`, `pop_seen_at`; все
переходы пишутся в `audit_log`. Состояния, которые видит пользователь, — в `docs/user-manual.md`.

## Протокол устройства (MQTT)

Полностью — `mqtt-topics.md`. Кратко: телеметрия — одно сообщение на метрику
`{"device_id","metric","value","unit","ts"}` (≈ 113 байт payload, топик 36 байт), QoS 0; статус
`{"online","relay","ts"}` — QoS 1, retained, тот же топик — LWT `offline`; команды `commands/req` QoS 1 с
`command_id`, `type`, `params`, `ttl_sec`, `ts`; ответ `commands/res` QoS 1. Устройство само идемпотентно
(помнит выполненные `command_id`, повтор QoS 1 не исполняет второй раз) и отказывается от команды с
истёкшим TTL (`result: expired`). Конфигурация — `config/desired` → применение 0,2–1 с → `config/reported`
(retained, с `version`).

## Edge-обработка

На устройстве: ограничение значений диапазоном датчика, TTL и идемпотентность команд, проверка конфигурации
(интервал телеметрии не меньше минимума — иначе `rejected`). В приложении (тоже «край» для BLE-режима):
дедупликация по `(device_id, metric, ts)`, throttle 4 Гц, детектор пропусков, гистерезис и EWMA-аномалии
(`core/rules`) — в режиме «Локально» правила работают без backend. Агрегации и rule engine для push — на
backend (`app/rules.py`: порог + гистерезис 0,5 °C + `delay_on` 30 с + cooldown 10 мин).

## Энергетический расчёт для батарейного датчика

Исходные данные (типовые значения из даташитов ESP32-C3 и SHT31 — **расчёт, не измерение**, железа нет):
deep sleep 10 мкА; пробуждение + чтение датчиков 50 мс при 20 мА; подключение к Wi-Fi + MQTT publish + отключение
1,5 с при 120 мА в среднем; BLE-advertising событие 3 мс при 15 мА. Батарея 2000 мА·ч, полезная ёмкость 80 %
(1600 мА·ч).

| Режим | Расчёт среднего тока | I_avg | Время работы |
|---|---|---:|---:|
| A. Как сейчас у симулятора: Wi-Fi + MQTT каждые 10 с | 120 мА × 1,5/10 + 0,01 | 18 мА | 1600/18 ≈ 89 ч ≈ **3,7 сут** |
| B. Измерять раз в 10 с, отправлять пачкой раз в 5 мин (буфер 30 точек, отправка с исходными `ts`) | 20 × 0,05/10 + 120 × 1,5/300 + 0,01 = 0,1 + 0,6 + 0,01 | 0,71 мА | 1600/0,71 ≈ 2250 ч ≈ **94 сут** |
| C. Отправка только при изменении > δ (0,2 °C) + heartbeat раз в 15 мин | 0,1 + 120 × 1,5/900 + 0,01 (изменения редки ночью) | ≈ 0,31 мА | ≈ **215 сут** |
| D. BLE-advertising раз в 1 с (данные в advertising, телефон/шлюз слушает) | 20 × 0,05/10 + 15 × 0,003/1 + 0,01 | ≈ 0,16 мА | ≈ **420 сут** |

**Вывод.** Режим A (постоянный Wi-Fi) для батареи неприемлем; доминирует подключение к Wi-Fi, а не измерение.
Пачки раз в 5 мин дают выигрыш в 25 раз (A → B). Протокол к этому готов: backend и приложение принимают
точки с исходным `ts` out-of-order и дедуплицируют по ключу `(device_id, metric, ts)`, график строится по `ts`
(Lab 12, буфер устройства 16:00–17:30 из практики 14). Цена — задержка данных до 5 мин, поэтому порог для
аварии (пожар/перегрев) устройство должно проверять само и отправлять немедленно, вне пачки. Реле в
батарейную версию не ставится: актуатор требует постоянной связи для приёма команд.

## Чего нет

OTA-обновления прошивки (только обзор в лекции), secure element для ключей устройства, настоящий ESP32 и
замеры тока. Сертификаты устройств для mTLS выпускает `scripts/gen_lab11_certs.sh` (CA стенда).

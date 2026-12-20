# 8. MQTT Topic Structure

Дата: 2026-12-20 · Версия: 1.0 · Автор: студент курса «Мобильные приложения IoT систем»

Брокер — Eclipse Mosquitto 2 (`mosquitto/mosquitto.conf`): `:1883` логин/пароль + ACL (на хосте проброшен
как **:1884**), `:8883` TLS 1.2+ с обязательным клиентским сертификатом (CN = username = device_key),
`:9001` MQTT over WebSocket. Анонимный доступ запрещён на всех портах. MQTT 3.1.1.

## Иерархия

```
tenants/{tenant}/devices/{device_key}/telemetry          устройство → backend
tenants/{tenant}/devices/{device_key}/status             устройство → backend   (retained, LWT)
tenants/{tenant}/devices/{device_key}/commands/req       backend → устройство
tenants/{tenant}/devices/{device_key}/commands/res       устройство → backend
tenants/{tenant}/devices/{device_key}/config/desired     backend → устройство   (retained)
tenants/{tenant}/devices/{device_key}/config/reported    устройство → backend   (retained)
provisioning/{device_id}/hello                           устройство до привязки → backend
provisioning/{device_id}/assign                          backend → устройство до привязки (retained)
```

Обоснование: тенант — первый сегмент, поэтому изоляция арендаторов выражается одним уровнем ACL и одной
подпиской backend `tenants/#`; `device_key` — третий сегмент, его ACL сопоставляет с логином (`%u`); вид
сообщения — в конце, поэтому backend подписывается на `tenants/+/devices/+/telemetry` и т. п. без `#` на
полном потоке. `provisioning/*` — отдельная ветка: до claim устройство не знает своего тенанта.

## Таблица топиков

| Топик (суффикс) | Направление | QoS | Retained | Публикатор | Подписчики | Обоснование QoS/retained |
|---|---|---|---|---|---|---|
| `…/telemetry` | dev → cloud | 0 | нет | устройство | backend (`tenants/+/devices/+/telemetry`, QoS 0) | точка раз в 10 с: потеря одной не критична, следующая придёт; QoS 1 удвоил бы трафик ради точки, которую дедупликация всё равно отбросит при повторе |
| `…/status` | dev → cloud | 1 | **да** | устройство; **LWT** брокера при обрыве (`{"online":false,"reason":"lwt"}`) | backend | новый подписчик сразу узнаёт последнее состояние; потеря «offline» недопустима |
| `…/commands/req` | cloud → dev | 1 | нет | backend (`POST /commands`) | устройство | команда должна дойти хотя бы раз; дубль гасит идемпотентность по `command_id`; retained нельзя — устройство выполнило бы старую команду при каждом переподключении |
| `…/commands/res` | dev → cloud | 1 | нет | устройство | backend | ack команды не должен теряться |
| `…/config/desired` | cloud → dev | 1 | **да** | backend (`PATCH /config`, claim) | устройство | устройство, бывшее офлайн, получает желаемое состояние при подключении |
| `…/config/reported` | dev → cloud | 1 | **да** | устройство | backend | фактическое состояние digital twin |
| `provisioning/{id}/hello` | dev → cloud | 1 | нет | устройство после Wi-Fi (`client_id = device_id`) | backend (`provisioning/+/hello`) | доставка pop для proof-of-presence |
| `provisioning/{id}/assign` | cloud → dev | 1 | **да** | backend при claim / unclaim (`{"revoked":true}`) | устройство | устройство получает тенант, даже если подписалось позже claim |

QoS 2 не используется: цену четырёх пакетов на сообщение заменяет идемпотентность на уровне приложения
(`command_id`, PK телеметрии). Persistent session (`clean_session=false`) у устройств нет — пропущенные
команды не нужны: у них TTL, а актуальное состояние приходит через retained `config/desired`.

## Payload (JSON-схемы)

**telemetry** — одно сообщение на метрику (≈ 113 байт, измерено):

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "type": "object",
  "required": ["metric", "value", "ts"],
  "properties": {
    "device_id": {"type": "string"},
    "metric": {"type": "string", "enum": ["temperature", "humidity", "pressure", "light", "soil_moisture", "soil_temp", "motion", "battery", "power", "voltage", "current"]},
    "value": {"type": "number"},
    "unit": {"type": "string"},
    "ts": {"type": "string", "format": "date-time"}
  }
}
```

Backend принимает и массив таких объектов (пачка из буфера устройства, `lab_device.py`, provisionable
device). Битый JSON отбрасывается без падения воркера (проверено `--chaos`).

**status**: `{"online": boolean, "relay": boolean, "ts": date-time, "reason"?: "lwt" | "manual"}`;
`lab_device.py` (Lab 6) шлёт старый формат `{"status": "online" | "offline"}` — backend понимает оба.

**commands/req**:

```json
{"type": "object", "required": ["command_id", "type"],
 "properties": {
   "command_id": {"type": "string", "format": "uuid"},
   "type": {"type": "string", "enum": ["relay", "identify", "reboot"]},
   "params": {"type": "object"},
   "ttl_sec": {"type": "integer", "maximum": 3600},
   "ts": {"type": "string", "format": "date-time", "description": "момент публикации; устройство отбрасывает команду, если ts + ttl_sec < now"}}}
```

**commands/res**: `{"command_id": uuid, "result": "ok" | "error" | "expired", "state"?: {"relay": bool}, "reason"?: string, "duplicate"?: true, "ts": date-time}`.

**config/desired**: `{"version": integer, "telemetry_interval"?: integer, "threshold_low"?: number, "threshold_high"?: number}`;
**config/reported**: то же + фактические значения; при отказе — прежние значения и прежняя `version`
(приложение показывает «не приняло» по таймауту 60 с).

**provisioning/hello**: `{"pop": hex(16 байт), "model": string, "fw": string}`;
**provisioning/assign**: `{"tenant": string, "device_key": string, "ts": date-time}` или `{"revoked": true, "reason": string}`.

## ACL (`mosquitto/acl`)

```
# Устройства: логин MQTT = device_id (%u) — только свои топики
pattern write tenants/+/devices/%u/telemetry
pattern write tenants/+/devices/%u/status
pattern read  tenants/+/devices/%u/commands/req
pattern write tenants/+/devices/%u/commands/res
pattern write tenants/+/devices/%u/config/reported
pattern read  tenants/+/devices/%u/config/desired
# До привязки: client_id = device_id (%c)
pattern write provisioning/%c/hello
pattern read  provisioning/%c/assign

user backend           # ingest: читает всё, пишет только команды/desired/assign
topic read  tenants/#
topic write tenants/+/devices/+/commands/req
topic write tenants/+/devices/+/config/desired
topic read  provisioning/+/hello
topic write provisioning/+/assign

user mobile            # прямой режим приложения (учебно, Lab 6): только тенант t1, без config
topic read  tenants/t1/devices/+/telemetry
topic read  tenants/t1/devices/+/status
topic read  tenants/t1/devices/+/commands/res
topic write tenants/t1/devices/+/commands/req

user simulator         # общий логин симулятора шаблона (все устройства)
topic write tenants/+/devices/+/telemetry
…
```

Проверено (`docs/lab06/acl.txt`, `docs/lab11/mqtt-tls.txt`): dev-000 не получает команды dev-001;
телеметрия «от имени» dev-001 не доставляется; анонимное подключение — `not authorised`; на :8883 без
сертификата нашего CA подключиться нельзя. Особенность Mosquitto 2.1: на запрещённую подписку брокер отвечает
SUBACK «Granted», но сообщения не доставляет — проверять нужно доставку, а не код ответа.

**Известные слабые места ACL** (подробно — threat model): (1) тенант в паттерне — `+`, т. е. устройство может
писать в свой `device_key` **любого** тенанта; при `MQTT_AUTO_PROVISION=true` (стенд) backend создаёт такое
устройство у чужого арендатора — воспроизведено и закрыто флагом `MQTT_AUTO_PROVISION=false` для production
(`docs/final/mqtt-auto-provision.txt`); (2) общий логин `simulator` с правами на все устройства — допустим только
на стенде; (3) `mobile` — общий логин в APK для учебного прямого режима, в production-сборке не используется
(режим `REALTIME=ws`).

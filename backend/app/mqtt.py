"""MQTT-мост: ingest телеметрии/статусов/ответов на команды + исходящие публикации.

Два направления в одном компоненте, но строго разделённые:
  * reader  — брокер → буфер → пачечная запись в TimescaleDB;
  * writer  — очередь исходящих (её наполняют HTTP-обработчики) → брокер.
HTTP-обработчик никогда не публикует напрямую: клиент MQTT живёт только
внутри своей задачи и переживает переподключения, не ломая запрос API.
"""
import asyncio
import json
import logging
import uuid
from datetime import datetime, timezone

import aiomqtt
from sqlalchemy import select, update
from sqlalchemy.dialects.postgresql import insert as pg_insert

from app import cache
from app.config import settings
from app.db import SessionLocal
from app.models import Command, Device, Telemetry, Tenant
from app.alerts import service as alert_service
from app.realtime import ws_hub

log = logging.getLogger("miot.mqtt")
UTC = timezone.utc

TOPIC_TELEMETRY = "tenants/+/devices/+/telemetry"
TOPIC_STATUS = "tenants/+/devices/+/status"
TOPIC_CMD_RES = "tenants/+/devices/+/commands/res"
TOPIC_CFG_REPORTED = "tenants/+/devices/+/config/reported"
# Lab 10: ещё не привязанное устройство пишет сюда (ACL: только свой client_id)
TOPIC_PROV_HELLO = "provisioning/+/hello"

# result устройства → status команды в нашей модели
RESULT_TO_STATUS = {"ok": "acked", "expired": "expired", "error": "failed"}


def _parse_ts(raw: str | None) -> datetime:
    if not raw:
        return datetime.now(UTC)
    try:
        return datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return datetime.now(UTC)


class Outbound:
    __slots__ = ("topic", "payload", "qos", "retain")

    def __init__(self, topic: str, payload: dict | None, qos: int = 1, retain: bool = False):
        self.topic = topic
        # None -> пустое retained-сообщение: брокер удаляет сохранённое значение
        self.payload = b"" if payload is None else json.dumps(payload)
        self.qos = qos
        self.retain = retain


class MqttBridge:
    def __init__(self) -> None:
        self.outbox: asyncio.Queue[Outbound] = asyncio.Queue(maxsize=10_000)
        self.connected = False
        self._buffer: list[dict] = []
        self._lock = asyncio.Lock()
        self._stop = asyncio.Event()
        self._task: asyncio.Task | None = None
        # (tenant_slug, device_key) -> device_id; чтобы не ходить в БД на каждое сообщение
        self._devices: dict[tuple[str, str], uuid.UUID] = {}

    # ----------------------- жизненный цикл -----------------------
    def start(self) -> None:
        self._task = asyncio.create_task(self._run(), name="mqtt-bridge")

    async def stop(self) -> None:
        self._stop.set()
        if self._task:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
        await self._flush()

    async def _run(self) -> None:
        backoff = 1.0
        while not self._stop.is_set():
            try:
                async with aiomqtt.Client(
                    hostname=settings.mqtt_host,
                    port=settings.mqtt_port,
                    username=settings.mqtt_username or None,
                    password=settings.mqtt_password or None,
                    identifier=f"miot-backend-{uuid.uuid4().hex[:8]}",
                    keepalive=30,
                ) as client:
                    log.info("MQTT connected to %s:%s", settings.mqtt_host, settings.mqtt_port)
                    self.connected = True
                    backoff = 1.0
                    for topic, qos in (
                        (TOPIC_TELEMETRY, 0),
                        (TOPIC_STATUS, 1),
                        (TOPIC_CMD_RES, 1),
                        (TOPIC_CFG_REPORTED, 1),
                        (TOPIC_PROV_HELLO, 1),
                    ):
                        await client.subscribe(topic, qos=qos)

                    tasks = [
                        asyncio.create_task(self._reader(client)),
                        asyncio.create_task(self._writer(client)),
                        asyncio.create_task(self._flusher()),
                    ]
                    try:
                        await asyncio.gather(*tasks)
                    finally:
                        for t in tasks:
                            t.cancel()
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # noqa: BLE001
                self.connected = False
                if self._stop.is_set():
                    break
                log.warning("MQTT error: %s; reconnect in %.0fs", exc, backoff)
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 30.0)   # экспоненциальный backoff
        self.connected = False

    # ----------------------- входящий поток -----------------------
    async def _reader(self, client: aiomqtt.Client) -> None:
        async for msg in client.messages:
            try:
                await self._handle(msg.topic.value, msg.payload)
            except Exception as exc:  # noqa: BLE001 — одно битое сообщение не валит воркер
                log.warning("ingest failed on %s: %s", msg.topic.value, exc)

    async def _handle(self, topic: str, raw: bytes) -> None:
        parts = topic.split("/")
        if len(parts) == 3 and parts[0] == "provisioning" and parts[2] == "hello":
            await self._on_provisioning_hello(parts[1], raw)
            return
        if len(parts) < 5 or parts[0] != "tenants" or parts[2] != "devices":
            return
        tenant_slug, device_key = parts[1], parts[3]
        kind = "/".join(parts[4:])

        try:
            payload = json.loads(raw)
        except (json.JSONDecodeError, UnicodeDecodeError):
            log.debug("malformed payload on %s", topic)   # chaos-режим шлёт битые пакеты
            return

        device_id = await self._device_id(tenant_slug, device_key)
        if device_id is None:
            log.warning("unknown device %s/%s: %s dropped (MQTT_AUTO_PROVISION=false)",
                        tenant_slug, device_key, kind)
            return

        if kind == "telemetry":
            await self._on_telemetry(device_id, payload)
            await self._push_ws_telemetry(device_key, payload)   # Lab 7: realtime
            await self._rules(alert_service.on_points(
                device_id, [p for p in (payload if isinstance(payload, list) else [payload])
                            if isinstance(p, dict)]))
        elif kind == "status":
            await self._on_status(device_id, payload)
            await self._push_ws_status(device_key, payload)       # Lab 7: realtime
            if isinstance(payload, dict):
                online = bool(payload.get("online")) if "online" in payload \
                    else payload.get("status") == "online"
                await self._rules(alert_service.on_status(device_id, online))
        elif kind == "commands/res":
            await self._on_command_result(device_id, payload)
        elif kind == "config/reported":
            await self._on_config_reported(device_id, payload)

    @staticmethod
    async def _rules(coro) -> None:
        """Lab 11: ошибка rule engine не должна ронять ingest."""
        try:
            await coro
        except Exception:  # noqa: BLE001
            log.exception("rule engine failed")

    async def _device_id(self, tenant_slug: str, device_key: str) -> uuid.UUID | None:
        """Auto-provisioning: устройство появляется в БД при первом же сообщении.
        При MQTT_AUTO_PROVISION=false неизвестное устройство -> None (сообщение отбрасывается)."""
        cached = self._devices.get((tenant_slug, device_key))
        if cached:
            return cached

        async with SessionLocal() as s:
            tenant = (await s.execute(
                select(Tenant).where(Tenant.slug == tenant_slug)
            )).scalar_one_or_none()
            if tenant is None and not settings.mqtt_auto_provision:
                return None
            if tenant is None:
                tenant = Tenant(slug=tenant_slug, name=f"Tenant {tenant_slug}")
                s.add(tenant)
                await s.flush()

            device = (await s.execute(
                select(Device).where(
                    Device.tenant_id == tenant.id, Device.device_key == device_key
                )
            )).scalar_one_or_none()
            if device is None and not settings.mqtt_auto_provision:
                return None
            if device is None:
                device = Device(
                    tenant_id=tenant.id,
                    device_key=device_key,
                    name=device_key,
                    config_desired={},
                    config_reported={},
                )
                s.add(device)
                log.info("auto-provisioned device %s/%s", tenant_slug, device_key)
            await s.commit()
            self._devices[(tenant_slug, device_key)] = device.id
            return device.id

    async def _on_telemetry(self, device_id: uuid.UUID, payload: dict) -> None:
        points = payload if isinstance(payload, list) else [payload]
        async with self._lock:
            for p in points:
                if "metric" not in p or "value" not in p:
                    continue
                self._buffer.append({
                    "device_id": device_id,
                    "metric": str(p["metric"])[:64],
                    "value": float(p["value"]),
                    "unit": (str(p["unit"])[:16] if p.get("unit") else None),
                    "ts": _parse_ts(p.get("ts")),
                })
            full = len(self._buffer) >= settings.ingest_batch_size
        if full:
            await self._flush()

    # ----------------------- Lab 7: WebSocket ---------------------
    async def _push_ws_telemetry(self, device_key: str, payload) -> None:
        """Каждая принятая точка -> Redis pub/sub -> WS-клиенты, подписанные на device_key.
        Ошибка доставки в WS не должна ломать ingest."""
        points = payload if isinstance(payload, list) else [payload]
        for p in points:
            if not isinstance(p, dict) or "metric" not in p or "value" not in p:
                continue
            try:
                await ws_hub.publish_telemetry({
                    "device_id": device_key,
                    "metric": str(p["metric"]),
                    "value": float(p["value"]),
                    "unit": p.get("unit"),
                    "ts": p.get("ts") or ws_hub.now_iso(),
                })
            except Exception as exc:  # noqa: BLE001
                log.debug("ws publish failed: %s", exc)

    async def _push_ws_status(self, device_key: str, payload) -> None:
        if not isinstance(payload, dict):
            return
        st = payload.get("status")
        if st is None and "online" in payload:
            st = "online" if payload.get("online") else "offline"
        if st is None:
            return
        try:
            await ws_hub.publish_status(device_key, str(st), payload.get("ts"))
        except Exception as exc:  # noqa: BLE001
            log.debug("ws status publish failed: %s", exc)

    async def _on_provisioning_hello(self, raw_id: str, raw: bytes) -> None:
        """Устройство вышло в сеть после BLE-provisioning и вернуло pop.
        Храним только хеш и время: claim сверит pop из приложения с ним."""
        try:
            device_id = uuid.UUID(raw_id)
            payload = json.loads(raw)
            pop = str(payload["pop"])
        except (ValueError, KeyError, TypeError, json.JSONDecodeError, UnicodeDecodeError):
            log.debug("bad provisioning hello on %s", raw_id)
            return
        if not 16 <= len(pop) <= 64:
            return
        from app.provisioning import sha256_hex   # без цикла импортов
        async with SessionLocal() as s:
            res = await s.execute(
                update(Device)
                .where(Device.id == device_id, Device.state == "unclaimed")
                .values(pop_hash=sha256_hex(pop), pop_seen_at=datetime.now(UTC),
                        model=payload.get("model") or Device.model)
            )
            await s.commit()
        log.info("provisioning hello from %s (known=%s)", device_id, bool(res.rowcount))

    def forget(self, device_id: uuid.UUID) -> None:
        """Сбросить кэш topic -> device_id (после unclaim топики освобождаются)."""
        for k, v in list(self._devices.items()):
            if v == device_id:
                del self._devices[k]

    async def clear_retained(self, topic: str) -> None:
        await self.outbox.put(Outbound(topic, None, qos=1, retain=True))

    async def _on_status(self, device_id: uuid.UUID, payload: dict) -> None:
        # два формата: {"online": true} (iot_simulator) и {"status": "online"} (lab_device)
        if "online" in payload:
            online = bool(payload.get("online"))
        else:
            online = payload.get("status") == "online"
        relay = bool(payload.get("relay"))
        seen = _parse_ts(payload.get("ts"))
        async with SessionLocal() as s:
            await s.execute(
                update(Device)
                .where(Device.id == device_id)
                .values(online=online, relay=relay, last_seen=seen)
            )
            await s.commit()
        await cache.set_state(str(device_id), {
            "online": online, "relay": relay, "ts": seen.isoformat(),
            "reason": payload.get("reason"),
        })

    async def _on_command_result(self, device_id: uuid.UUID, payload: dict) -> None:
        raw_id = payload.get("command_id")
        if not raw_id:
            return
        try:
            command_id = uuid.UUID(str(raw_id))
        except ValueError:
            return
        status = RESULT_TO_STATUS.get(payload.get("result"), "failed")
        async with SessionLocal() as s:
            await s.execute(
                update(Command)
                .where(Command.command_id == command_id, Command.device_id == device_id)
                .values(status=status, result=payload, acked_at=datetime.now(UTC))
            )
            await s.commit()
        log.info("command %s -> %s", command_id, status)

    async def _on_config_reported(self, device_id: uuid.UUID, payload: dict) -> None:
        if not isinstance(payload, dict):
            return
        async with SessionLocal() as s:
            await s.execute(
                update(Device).where(Device.id == device_id).values(config_reported=payload)
            )
            await s.commit()

    # ----------------------- запись пачками -----------------------
    async def _flusher(self) -> None:
        while True:
            await asyncio.sleep(settings.ingest_flush_interval)
            await self._flush()

    async def _flush(self) -> None:
        async with self._lock:
            batch, self._buffer = self._buffer, []
        if not batch:
            return
        try:
            async with SessionLocal() as s:
                # Дубликат (QoS 1 / chaos-режим) гасится на уровне PK.
                stmt = pg_insert(Telemetry).values(batch).on_conflict_do_nothing(
                    index_elements=["device_id", "metric", "ts"]
                )
                await s.execute(stmt)
                await s.commit()
        except Exception as exc:  # noqa: BLE001
            log.error("telemetry flush failed (%d points): %s", len(batch), exc)

    # ----------------------- исходящий поток ----------------------
    async def _writer(self, client: aiomqtt.Client) -> None:
        while True:
            item = await self.outbox.get()
            try:
                await client.publish(item.topic, item.payload, qos=item.qos,
                                     retain=item.retain)
            except Exception:  # noqa: BLE001 — вернуть в очередь, переподключение доставит
                await self.outbox.put(item)
                raise
            finally:
                self.outbox.task_done()

    async def publish(self, topic: str, payload: dict, qos: int = 1,
                      retain: bool = False) -> None:
        await self.outbox.put(Outbound(topic, payload, qos, retain))


bridge = MqttBridge()

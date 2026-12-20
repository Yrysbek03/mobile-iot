#!/usr/bin/env python3
"""
Python IoT Simulator — курс «Мобильные приложения IoT систем».

Эмулирует парк IoT-устройств: публикует телеметрию в MQTT, поддерживает
retained status + LWT, принимает команды (идемпотентно) и desired-конфигурацию,
умеет вносить управляемые отказы (chaos) и генерировать историю (backfill).

Примеры запуска:
    python iot_simulator.py --devices 5 --interval 10
    python iot_simulator.py --devices 500 --interval 1          # нагрузочный режим
    python iot_simulator.py --backfill-days 30 --speedup 3600   # генерация истории
    python iot_simulator.py --chaos --control-port 8765         # отказы + ручное управление

Ручное управление (для демонстрации на защите):
    curl -X POST localhost:8765/inject  -H 'Content-Type: application/json' \
         -d '{"device":"dev-000","metric":"temperature","delta":15,"seconds":120}'
    curl -X POST localhost:8765/offline -H 'Content-Type: application/json' \
         -d '{"device":"dev-001","seconds":90}'
    curl localhost:8765/state
"""
from __future__ import annotations

import argparse
import asyncio
import contextlib
import json
import math
import random
import signal
import sys
import uuid
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta, timezone

try:
    import aiomqtt
except ImportError:  # pragma: no cover
    sys.exit("Требуется aiomqtt:  pip install -r requirements.txt")


UTC = timezone.utc


def iso(ts: datetime) -> str:
    return ts.astimezone(UTC).isoformat().replace("+00:00", "Z")


# --------------------------------------------------------------------------- #
#  Модель сигнала
# --------------------------------------------------------------------------- #

@dataclass
class MetricSpec:
    """Описание одной метрики: суточный цикл + тренд + инерционный (AR(1)) шум."""
    name: str
    unit: str
    base: float
    amplitude: float = 0.0
    period_s: float = 86400.0
    noise_sigma: float = 0.1
    rho: float = 0.85              # инерция шума: реальные величины не «дребезжат» белым шумом
    vmin: float = -1e9
    vmax: float = 1e9
    trend_per_day: float = 0.0
    decimals: int = 2
    _noise: float = field(default=0.0, repr=False, compare=False)

    def sample(self, t: datetime, rnd: random.Random) -> float:
        secs = t.timestamp()
        cycle = self.amplitude * math.sin(2 * math.pi * secs / self.period_s)
        self._noise = self.rho * self._noise + rnd.gauss(0.0, self.noise_sigma)
        trend = self.trend_per_day * ((secs / 86400.0) % 30.0)
        v = self.base + cycle + trend + self._noise
        return max(self.vmin, min(self.vmax, v))


PROFILES: dict[str, list[MetricSpec]] = {
    "env": [
        MetricSpec("temperature", "C",   22.0, 4.0,   86400, 0.15, vmin=-40, vmax=85),
        MetricSpec("humidity",    "%",   55.0, 12.0,  86400, 0.50, vmin=0,   vmax=100),
        MetricSpec("pressure",    "hPa", 1013.0, 3.0, 86400, 0.20, vmin=800, vmax=1100),
        MetricSpec("light",       "lux", 400.0, 400.0, 86400, 20.0, vmin=0,  vmax=100000, decimals=0),
    ],
    "soil": [
        MetricSpec("soil_moisture", "%",  35.0, 5.0, 86400, 0.30, vmin=0, vmax=100,
                   trend_per_day=-1.2),
        MetricSpec("soil_temp",     "C",  18.0, 3.0, 86400, 0.10),
    ],
    "motion": [
        MetricSpec("motion",  "bool", 0.0, 0.0, 86400, 0.0, vmin=0, vmax=1, decimals=0),
        MetricSpec("battery", "%",   95.0, 0.0, 86400, 0.02, vmin=0, vmax=100,
                   trend_per_day=-0.15),
    ],
    "power": [
        MetricSpec("power",   "W",   350.0, 250.0, 86400, 15.0, vmin=0, vmax=5000, decimals=1),
        MetricSpec("voltage", "V",   230.0, 2.0,   86400, 0.5,  vmin=180, vmax=260),
        MetricSpec("current", "A",   1.5,   1.1,   86400, 0.08, vmin=0, vmax=32, decimals=3),
    ],
}


# --------------------------------------------------------------------------- #
#  Виртуальное устройство
# --------------------------------------------------------------------------- #

class VirtualDevice:
    """Одно виртуальное устройство: телеметрия, статус, команды, digital twin."""

    MAX_COMMAND_MEMORY = 200

    def __init__(self, device_id: str, tenant: str, profile: str, seed: int):
        self.id = device_id
        self.tenant = tenant
        self.profile = profile
        # копии спецификаций — у каждого устройства своё состояние шума
        self.metrics = [replace(m, _noise=0.0) for m in PROFILES[profile]]
        self.rnd = random.Random(seed)
        self.relay_on = False
        self.online = True
        self.config: dict = {"telemetry_interval": 10, "threshold_high": 30.0, "version": 0}
        self.executed: dict[str, dict] = {}
        self.anomaly_until: datetime | None = None
        self.anomaly_metric: str | None = None
        self.anomaly_delta: float = 0.0
        self.stuck_metric: str | None = None
        self.offline_until: datetime | None = None
        self._last: dict[str, float] = {}

    # ---- топики ----
    def topic(self, kind: str) -> str:
        return f"tenants/{self.tenant}/devices/{self.id}/{kind}"

    # ---- телеметрия ----
    def telemetry(self, now: datetime) -> list[dict]:
        points: list[dict] = []
        for m in self.metrics:
            if self.stuck_metric == m.name and m.name in self._last:
                v = self._last[m.name]                      # «залипший» датчик
            else:
                if m.name == "motion":
                    v = 1.0 if self.rnd.random() < 0.06 else 0.0
                else:
                    v = m.sample(now, self.rnd)
                if (self.anomaly_until and now < self.anomaly_until
                        and (self.anomaly_metric in (None, m.name))):
                    v += self.anomaly_delta
                # физическая связь актуатора и среды: включённое реле греет
                if m.name == "temperature" and self.relay_on:
                    v += 6.0
                v = max(m.vmin, min(m.vmax, v))
            self._last[m.name] = v
            points.append({
                "device_id": self.id,
                "metric": m.name,
                "value": round(v, m.decimals),
                "unit": m.unit,
                "ts": iso(now),
            })
        return points

    def status_payload(self, online: bool, reason: str | None = None) -> str:
        body: dict = {"online": online, "relay": self.relay_on, "ts": iso(datetime.now(UTC))}
        if reason:
            body["reason"] = reason
        return json.dumps(body)

    # ---- команды ----
    def handle_command(self, payload: dict) -> dict:
        cmd_id = payload.get("command_id")
        if not cmd_id:
            return {"command_id": None, "result": "error",
                    "reason": "missing command_id", "ts": iso(datetime.now(UTC))}

        if cmd_id in self.executed:
            # Идемпотентность: повторная доставка QoS 1 не выполняет команду дважды.
            return {**self.executed[cmd_id], "duplicate": True}

        ctype = payload.get("type")
        params = payload.get("params") or {}

        # TTL: устройство само отказывается исполнять протухшую команду
        ttl = payload.get("ttl_sec")
        issued = payload.get("ts")
        if ttl and issued:
            try:
                issued_at = datetime.fromisoformat(issued.replace("Z", "+00:00"))
                if datetime.now(UTC) - issued_at > timedelta(seconds=float(ttl)):
                    res = {"command_id": cmd_id, "result": "expired",
                           "reason": "command TTL exceeded"}
                    res["ts"] = iso(datetime.now(UTC))
                    self._remember(cmd_id, res)
                    return res
            except (ValueError, TypeError):
                pass

        if ctype == "relay":
            self.relay_on = bool(params.get("on"))
            res = {"command_id": cmd_id, "result": "ok",
                   "state": {"relay": self.relay_on}}
        elif ctype == "reboot":
            res = {"command_id": cmd_id, "result": "ok", "note": "rebooting"}
        elif ctype == "identify":
            res = {"command_id": cmd_id, "result": "ok", "note": "blinking"}
        else:
            res = {"command_id": cmd_id, "result": "error",
                   "reason": f"unknown command type: {ctype}"}

        res["ts"] = iso(datetime.now(UTC))
        self._remember(cmd_id, res)
        return res

    def _remember(self, cmd_id: str, res: dict) -> None:
        self.executed[cmd_id] = res
        while len(self.executed) > self.MAX_COMMAND_MEMORY:
            self.executed.pop(next(iter(self.executed)))

    # ---- конфигурация (desired → reported) ----
    def apply_config(self, desired: dict) -> dict:
        incoming = int(desired.get("version", 0))
        if incoming < int(self.config.get("version", 0)):
            return dict(self.config)          # не откатываемся на более старую версию
        for k, v in desired.items():
            self.config[k] = v
        self.config["version"] = incoming
        return dict(self.config)


# --------------------------------------------------------------------------- #
#  Симулятор
# --------------------------------------------------------------------------- #

class Simulator:
    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.devices: list[VirtualDevice] = [
            VirtualDevice(f"dev-{i:03d}", args.tenant, args.profile, seed=args.seed + i)
            for i in range(args.devices)
        ]
        self.by_id = {d.id: d for d in self.devices}
        self.stop = asyncio.Event()
        self.published = 0

    # ---------------- основной запуск ----------------
    async def run(self) -> None:
        will = aiomqtt.Will(
            topic=self.devices[0].topic("status"),
            payload=self.devices[0].status_payload(False, "lwt"),
            qos=1, retain=True,
        )
        backoff = 1.0
        while not self.stop.is_set():
            try:
                async with aiomqtt.Client(
                    hostname=self.args.host,
                    port=self.args.port,
                    username=self.args.user or None,
                    password=self.args.password or None,
                    will=will,
                    keepalive=self.args.keepalive,
                    identifier=f"simulator-{uuid.uuid4().hex[:8]}",
                ) as client:
                    print(f"[sim] connected to {self.args.host}:{self.args.port}, "
                          f"{len(self.devices)} devices, profile={self.args.profile}")
                    backoff = 1.0
                    await self._announce(client)

                    if self.args.backfill_days:
                        await self._backfill(client)

                    tasks = [
                        asyncio.create_task(self._telemetry_loop(client)),
                        asyncio.create_task(self._inbound_loop(client)),
                        asyncio.create_task(self._stats_loop()),
                    ]
                    if self.args.chaos:
                        tasks.append(asyncio.create_task(self._chaos_loop(client)))
                    if self.args.control_port:
                        tasks.append(asyncio.create_task(self._control_server(client)))
                    try:
                        await asyncio.gather(*tasks)
                    finally:
                        for t in tasks:
                            t.cancel()
            except aiomqtt.MqttError as exc:
                if self.stop.is_set():
                    break
                print(f"[sim] MQTT error: {exc}; reconnect in {backoff:.0f}s")
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 30.0)   # экспоненциальный backoff

    async def _announce(self, client: aiomqtt.Client) -> None:
        for d in self.devices:
            await client.publish(d.topic("status"), d.status_payload(True),
                                 qos=1, retain=True)
            await client.subscribe(d.topic("commands/req"), qos=1)
            await client.subscribe(d.topic("config/desired"), qos=1)
            await client.publish(d.topic("config/reported"),
                                 json.dumps(d.config), qos=1, retain=True)

    # ---------------- телеметрия ----------------
    async def _telemetry_loop(self, client: aiomqtt.Client) -> None:
        while not self.stop.is_set():
            now = datetime.now(UTC)
            for d in self.devices:
                if d.offline_until and now >= d.offline_until:
                    d.offline_until, d.online = None, True
                    await client.publish(d.topic("status"), d.status_payload(True),
                                         qos=1, retain=True)
                if not d.online:
                    continue
                for point in d.telemetry(now):
                    payload = json.dumps(point)
                    if self.args.chaos and random.random() < 0.004:
                        payload = payload[: max(4, len(payload) // 2)]   # битый пакет
                    await client.publish(d.topic("telemetry"), payload, qos=0)
                    self.published += 1
                    if self.args.chaos and random.random() < 0.008:
                        await client.publish(d.topic("telemetry"), payload, qos=0)  # дубликат
                        self.published += 1
            await asyncio.sleep(self.args.interval)

    # ---------------- команды и конфигурация ----------------
    async def _inbound_loop(self, client: aiomqtt.Client) -> None:
        async for msg in client.messages:
            topic = msg.topic.value
            parts = topic.split("/")
            if len(parts) < 5:
                continue
            device = self.by_id.get(parts[3])
            if device is None:
                continue
            try:
                payload = json.loads(msg.payload)
            except (json.JSONDecodeError, UnicodeDecodeError):
                print(f"[sim] {device.id}: malformed payload on {topic}")
                continue

            if topic.endswith("commands/req"):
                await asyncio.sleep(random.uniform(0.05, 0.3))   # исполнение занимает время
                res = device.handle_command(payload)
                await client.publish(device.topic("commands/res"),
                                     json.dumps(res), qos=1)
                await client.publish(device.topic("status"),
                                     device.status_payload(True), qos=1, retain=True)
                print(f"[sim] {device.id}: command {res.get('command_id')} -> {res['result']}")
            elif topic.endswith("config/desired"):
                cfg = device.apply_config(payload)
                await asyncio.sleep(random.uniform(0.2, 1.0))     # применение не мгновенно
                await client.publish(device.topic("config/reported"),
                                     json.dumps(cfg), qos=1, retain=True)
                print(f"[sim] {device.id}: config v{cfg.get('version')} applied")

    # ---------------- генерация истории ----------------
    async def _backfill(self, client: aiomqtt.Client) -> None:
        days = self.args.backfill_days
        step = timedelta(seconds=self.args.backfill_interval)
        start = datetime.now(UTC) - timedelta(days=days)
        total = int(days * 86400 / self.args.backfill_interval)
        print(f"[sim] backfill: {days} days, step {self.args.backfill_interval}s, "
              f"~{total * len(self.devices) * len(self.devices[0].metrics)} points")
        t, sent = start, 0
        while t < datetime.now(UTC) and not self.stop.is_set():
            for d in self.devices:
                for point in d.telemetry(t):
                    await client.publish(d.topic("telemetry"), json.dumps(point), qos=0)
                    sent += 1
            t += step
            if sent % 5000 < len(self.devices) * len(self.devices[0].metrics):
                print(f"[sim] backfill progress: {sent} points, at {iso(t)}")
                await asyncio.sleep(0.05)      # не захлёбываем брокер и ingest
        print(f"[sim] backfill done: {sent} points")

    # ---------------- режим отказов ----------------
    async def _chaos_loop(self, client: aiomqtt.Client) -> None:
        while not self.stop.is_set():
            await asyncio.sleep(random.uniform(60, 180))
            d = random.choice(self.devices)
            event = random.choice(["offline", "stuck", "anomaly"])
            if event == "offline":
                secs = random.uniform(30, 120)
                d.online = False
                d.offline_until = datetime.now(UTC) + timedelta(seconds=secs)
                await client.publish(d.topic("status"),
                                     d.status_payload(False, "chaos"), qos=1, retain=True)
                print(f"[chaos] {d.id} offline for {secs:.0f}s")
            elif event == "stuck":
                d.stuck_metric = random.choice([m.name for m in d.metrics])
                print(f"[chaos] {d.id} metric '{d.stuck_metric}' stuck")
                await asyncio.sleep(random.uniform(120, 300))
                d.stuck_metric = None
            else:
                d.anomaly_metric = None
                d.anomaly_delta = random.choice([12.0, -10.0])
                d.anomaly_until = datetime.now(UTC) + timedelta(seconds=90)
                print(f"[chaos] {d.id} anomaly delta={d.anomaly_delta}")

    async def _stats_loop(self) -> None:
        last = 0
        while not self.stop.is_set():
            await asyncio.sleep(30)
            rate = (self.published - last) / 30.0
            online = sum(1 for d in self.devices if d.online)
            print(f"[sim] published={self.published} ({rate:.1f} msg/s), "
                  f"online={online}/{len(self.devices)}")
            last = self.published

    # ---------------- HTTP-управление (для демонстраций) ----------------
    async def _control_server(self, client: aiomqtt.Client) -> None:
        async def handle(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
            try:
                request = await asyncio.wait_for(reader.read(8192), timeout=5)
                head, _, body = request.partition(b"\r\n\r\n")
                line = head.split(b"\r\n")[0].decode("utf-8", "replace")
                method, path = (line.split(" ") + ["", ""])[:2]
                payload = {}
                if body.strip():
                    with contextlib.suppress(json.JSONDecodeError):
                        payload = json.loads(body)
                result = await self._control_action(client, method, path, payload)
                data = json.dumps(result).encode()
                writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                             b"Content-Length: " + str(len(data)).encode() +
                             b"\r\nConnection: close\r\n\r\n" + data)
                await writer.drain()
            except Exception as exc:                      # noqa: BLE001 — управляющий сервер
                print(f"[control] error: {exc}")
            finally:
                writer.close()
                with contextlib.suppress(Exception):
                    await writer.wait_closed()

        server = await asyncio.start_server(handle, "0.0.0.0", self.args.control_port)
        print(f"[sim] control API on http://localhost:{self.args.control_port}")
        async with server:
            await server.serve_forever()

    async def _control_action(self, client, method: str, path: str, p: dict) -> dict:
        if path.startswith("/state"):
            return {"devices": [
                {"id": d.id, "online": d.online, "relay": d.relay_on,
                 "config": d.config, "stuck": d.stuck_metric,
                 "last": d._last} for d in self.devices]}
        if method != "POST":
            return {"error": "use POST /inject | /offline | /online | /stuck"}

        d = self.by_id.get(p.get("device", ""))
        if d is None:
            return {"error": f"unknown device {p.get('device')}"}

        if path.startswith("/inject"):
            d.anomaly_metric = p.get("metric")
            d.anomaly_delta = float(p.get("delta", 10.0))
            d.anomaly_until = datetime.now(UTC) + timedelta(seconds=float(p.get("seconds", 60)))
            return {"ok": True, "device": d.id, "delta": d.anomaly_delta,
                    "until": iso(d.anomaly_until)}
        if path.startswith("/offline"):
            secs = float(p.get("seconds", 60))
            d.online = False
            d.offline_until = datetime.now(UTC) + timedelta(seconds=secs)
            await client.publish(d.topic("status"), d.status_payload(False, "manual"),
                                 qos=1, retain=True)
            return {"ok": True, "device": d.id, "offline_for": secs}
        if path.startswith("/online"):
            d.online, d.offline_until = True, None
            await client.publish(d.topic("status"), d.status_payload(True),
                                 qos=1, retain=True)
            return {"ok": True, "device": d.id}
        if path.startswith("/stuck"):
            d.stuck_metric = p.get("metric")
            return {"ok": True, "device": d.id, "stuck": d.stuck_metric}
        return {"error": "unknown path"}

    async def shutdown(self) -> None:
        self.stop.set()


# --------------------------------------------------------------------------- #

def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description="IoT Simulator для курса Mobile IoT")
    ap.add_argument("--host", default="localhost", help="MQTT broker host")
    ap.add_argument("--port", type=int, default=1883)
    ap.add_argument("--user", default="")
    ap.add_argument("--password", default="")
    ap.add_argument("--tenant", default="t1")
    ap.add_argument("--devices", type=int, default=3)
    ap.add_argument("--profile", choices=sorted(PROFILES), default="env")
    ap.add_argument("--interval", type=float, default=10.0, help="секунд между публикациями")
    ap.add_argument("--keepalive", type=int, default=30)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--chaos", action="store_true", help="вносить отказы и аномалии")
    ap.add_argument("--control-port", type=int, default=0, help="HTTP-порт управления (0 = off)")
    ap.add_argument("--backfill-days", type=int, default=0, help="сгенерировать историю за N дней")
    ap.add_argument("--backfill-interval", type=int, default=60,
                    help="шаг генерации истории, секунд")
    return ap.parse_args()


async def amain() -> None:
    args = parse_args()
    sim = Simulator(args)
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        with contextlib.suppress(NotImplementedError):
            loop.add_signal_handler(sig, lambda: asyncio.create_task(sim.shutdown()))
    await sim.run()
    print("[sim] stopped")


if __name__ == "__main__":
    with contextlib.suppress(KeyboardInterrupt):
        asyncio.run(amain())

#!/usr/bin/env python3
"""Lab 10: виртуальное устройство с BLE-provisioning (вариант B силлабуса).

Жизненный цикл, как у прошивки ESP32:
  SETUP      реклама provisioning-сервиса a1b20001-…, ждёт Wi-Fi по BLE
  CONNECTING «подключается к Wi-Fi» (виртуальные точки доступа, см. --ap)
  UNCLAIMED  в сети: MQTT provisioning/{id}/hello {pop} — proof-of-presence
  ACTIVE     получил provisioning/{id}/assign → топики арендатора,
             телеметрия, config/desired → config/reported, команды
  revoke     (unclaim / factory reset) → забывает Wi-Fi → снова SETUP

BLE: «GATT поверх TCP», тот же протокол, что simulator/ble_peripheral.py
(приложение: --dart-define=BLE=sim, порт 8767). Wi-Fi credentials приходят
кадрами (MTU 23 по умолчанию — фрагментация обязательна) в конверте
AES-256-GCM; ключ = HKDF-SHA256(claim_secret, salt=device_id, "miot-prov-v1").
Открытый конверт устройство отклоняет (e:bad_auth).

Статусы (notify ProvStatus, ≤ 20 байт — влезают в один пакет при MTU 23):
  connecting · wifi_ok · mqtt_ok · e:auth_failed · e:ap_not_found ·
  e:no_internet · e:mqtt_failed · e:bad_auth · e:replay · e:bad_request

python simulator/provisionable_device.py --qr "$(cat docs/lab10/qr/last.txt)"
"""
import argparse
import asyncio
import json
import os
import random
import signal
import struct
import sys
import threading
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone

import paho.mqtt.client as mqtt
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

from ble_peripheral import (APP_TO_DEVICE, DIS, FIRMWARE, MANUFACTURER, MODEL, SERIAL,
                            Envelope, Reassembler)

PROV_SERVICE = "a1b20001-5d3c-4f6e-9a7b-0c1d2e3f4a5b"
WIFI_PROVISION = "a1b20002-5d3c-4f6e-9a7b-0c1d2e3f4a5b"
PROV_STATUS = "a1b20003-5d3c-4f6e-9a7b-0c1d2e3f4a5b"
PROV_INFO = b"miot-prov-v1"


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def log(msg: str) -> None:
    print(f"[{datetime.now().strftime('%H:%M:%S.%f')[:-3]}] {msg}", flush=True)


def crc8(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


def parse_qr(raw: str) -> tuple[str, str, str]:
    if not raw.startswith("MIOT:"):
        raise ValueError("not a MIOT QR")
    parts = raw[5:].split("|")
    if len(parts) != 5 or parts[0] != "1":
        raise ValueError("bad QR structure/version")
    if crc8("|".join(parts[:4]).encode()) != int(parts[4], 16):
        raise ValueError("bad CRC")
    return str(uuid.UUID(parts[1])), parts[2], parts[3]


def derive_key(secret: str, device_id: str) -> str:
    return HKDF(algorithm=SHA256(), length=32, salt=device_id.encode(),
                info=PROV_INFO).derive(secret.encode()).hex()


@dataclass
class AccessPoint:
    ssid: str
    psk: str
    band: float          # 2.4 | 5
    internet: bool = True


def parse_ap(spec: str) -> AccessPoint:
    # "ssid:psk:band[:nointernet]"
    p = spec.split(":")
    return AccessPoint(p[0], p[1], float(p[2]), not (len(p) > 3 and p[3] == "nointernet"))


DEFAULT_APS = [
    AccessPoint("MIoT-Lab", "miot-lab-2g", 2.4),
    AccessPoint("MIoT-Lab-5G", "miot-lab-5g", 5),            # устройство видит только 2.4 ГГц
    AccessPoint("MIoT-NoInternet", "miot-lab-2g", 2.4, internet=False),
]


class Device:
    def __init__(self, a):
        self.a = a
        self.device_id, self.secret, self.model = parse_qr(a.qr)
        self.name = f"MIoT-Setup-{self.device_id.replace('-', '')[-6:].upper()}"
        self.env = Envelope(derive_key(self.secret, self.device_id))
        self.aps = [parse_ap(s) for s in a.ap] if a.ap else DEFAULT_APS
        self.state = "SETUP"
        self.last_counter = 0
        self.wifi: AccessPoint | None = None
        self.pop: str | None = None
        # назначение от backend
        self.tenant: str | None = None
        self.device_key: str | None = None
        # конфигурация
        self.applied: dict = {"telemetry_interval": a.interval, "version": 0}
        self.temp, self.hum = 22.0 + random.uniform(-1, 1), 40.0
        self.relay = False
        self.executed: dict[str, dict] = {}
        self.mqtt: mqtt.Client | None = None
        self._lock = threading.Lock()
        self._tick = threading.Event()

    # --------------------------------------------------------------- MQTT
    @property
    def base(self) -> str:
        return f"tenants/{self.tenant}/devices/{self.device_key}"

    def _connect(self, will_topic: str | None) -> bool:
        """Блокирующее подключение (вызывается из executor)."""
        self._disconnect()
        # client_id = device_id: ACL `pattern … provisioning/%c/…` пускает
        # устройство только в его собственные топики provisioning
        c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=self.device_id,
                        clean_session=True)
        if self.a.user:
            c.username_pw_set(self.a.user, self.a.password)
        if will_topic:
            c.will_set(will_topic, json.dumps({"online": False, "reason": "lwt"}),
                       qos=1, retain=True)
        ready = threading.Event()
        result = {"ok": False}

        def on_connect(client, _u, _f, rc, _p=None):
            result["ok"] = not rc.is_failure
            if rc.is_failure:
                log(f"MQTT отказ: {rc}")
            ready.set()

        c.on_connect = on_connect
        c.on_message = self._on_message
        try:
            c.connect(self.a.mqtt_host, self.a.mqtt_port, keepalive=15)
        except OSError as e:
            log(f"MQTT недоступен: {e}")
            return False
        c.loop_start()
        if not ready.wait(8) or not result["ok"]:
            c.loop_stop()
            return False
        self.mqtt = c
        return True

    def _disconnect(self, offline: bool = False) -> None:
        c, self.mqtt = self.mqtt, None
        if c is None:
            return
        if offline and self.tenant:
            c.publish(f"{self.base}/status", json.dumps({"online": False, "ts": now_iso()}),
                      qos=1, retain=True).wait_for_publish(2)
        c.disconnect()
        c.loop_stop()

    def go_online_unclaimed(self) -> bool:
        if not self._connect(None):
            return False
        c = self.mqtt
        c.subscribe(f"provisioning/{self.device_id}/assign", qos=1)
        if self.a.no_hello:
            log("--no-hello: в сеть вышли, но backend об этом не узнает (сценарий таймаута)")
            return True
        info = c.publish(f"provisioning/{self.device_id}/hello", json.dumps({
            "pop": self.pop, "model": self.model, "fw": "2.0.0-sim", "ts": now_iso(),
        }), qos=1)
        info.wait_for_publish(5)
        log(f"hello отправлен (pop {self.pop[:6]}…): жду claim")
        return info.is_published()

    def go_active(self) -> None:
        if not self._connect(f"{self.base}/status"):
            log("не удалось переподключиться в топики арендатора")
            return
        c = self.mqtt
        c.subscribe(f"provisioning/{self.device_id}/assign", qos=1)
        c.subscribe(f"{self.base}/config/desired", qos=1)
        c.subscribe(f"{self.base}/commands/req", qos=1)
        self._publish_status()
        self.state = "ACTIVE"
        log(f"ACTIVE: {self.base}")

    def _publish_status(self) -> None:
        if self.mqtt:
            self.mqtt.publish(f"{self.base}/status", json.dumps(
                {"online": True, "relay": self.relay, "ts": now_iso()}), qos=1, retain=True)

    def _on_message(self, client, _u, msg) -> None:
        try:
            payload = json.loads(msg.payload) if msg.payload else None
        except json.JSONDecodeError:
            return
        topic = msg.topic
        if topic.endswith("/assign"):
            self._on_assign(payload)
        elif topic.endswith("/config/desired"):
            if payload:
                threading.Thread(target=self._on_desired, args=(payload,), daemon=True).start()
        elif topic.endswith("/commands/req") and payload:
            self._on_command(payload)

    def _on_assign(self, payload: dict | None) -> None:
        if not payload:
            return
        if payload.get("revoked"):
            if self.state != "ACTIVE":
                return     # retained-ревокация прошлого владельца, мы её уже отработали
            log(f"РЕВОКАЦИЯ ({payload.get('reason')}): factory reset → режим настройки")
            threading.Thread(target=self._factory_reset, daemon=True).start()
            return
        if self.state == "ACTIVE" and payload.get("device_key") == self.device_key:
            return
        self.tenant, self.device_key = payload["tenant"], payload["device_key"]
        log(f"назначен арендатору {self.tenant} как {self.device_key}")
        threading.Thread(target=self.go_active, daemon=True).start()

    def _factory_reset(self) -> None:
        self._disconnect(offline=True)
        self.state, self.wifi, self.pop = "SETUP", None, None
        self.tenant = self.device_key = None
        self.applied = {"telemetry_interval": self.a.interval, "version": 0}
        self.last_counter = 0

    def _on_desired(self, desired: dict) -> None:
        version = int(desired.get("version") or 0)
        with self._lock:
            if version <= int(self.applied.get("version") or 0):
                log(f"config v{version} не новее применённой — игнор (нет отката)")
                return
        time.sleep(self.a.config_delay)
        interval = desired.get("telemetry_interval", self.applied.get("telemetry_interval"))
        error = None
        if self.a.reject_config:
            error = "unsupported_by_firmware"
        elif not isinstance(interval, (int, float)) or not self.a.min_interval <= interval <= 3600:
            error = "interval_out_of_range"
        with self._lock:
            if error:
                report = {**self.applied, "rejected_version": version, "error": error}
                log(f"config v{version} ОТКЛОНЕНА: {error}")
            else:
                self.applied = {k: v for k, v in desired.items()
                                if k in ("telemetry_interval", "threshold_low",
                                         "threshold_high", "version")}
                report = {**self.applied, "applied_at": now_iso()}
                log(f"config v{version} применена: {self.applied}")
        if self.mqtt:
            self.mqtt.publish(f"{self.base}/config/reported", json.dumps(report),
                              qos=1, retain=True)
        self._tick.set()   # новый интервал — сразу

    def _on_command(self, cmd: dict) -> None:
        cid = str(cmd.get("command_id", ""))
        if cid in self.executed:
            res = self.executed[cid]
        else:
            on = (cmd.get("params") or {}).get("on")
            if cmd.get("type") == "relay" and isinstance(on, bool):
                self.relay = on
                res = {"command_id": cid, "result": "ok", "state": {"relay": on}}
                self._publish_status()
            elif cmd.get("type") == "identify":
                log("identify: мигаю индикатором")
                res = {"command_id": cid, "result": "ok"}
            else:
                res = {"command_id": cid, "result": "error", "message": "unsupported"}
            self.executed[cid] = res
        if self.mqtt:
            self.mqtt.publish(f"{self.base}/commands/res",
                              json.dumps({**res, "ts": now_iso()}), qos=1)

    def telemetry_loop(self) -> None:
        while True:
            interval = float(self.applied.get("telemetry_interval") or self.a.interval)
            self._tick.wait(interval)
            self._tick.clear()
            if self.state != "ACTIVE" or not self.mqtt:
                continue
            self.temp += random.uniform(-0.15, 0.15)
            self.hum = min(100, max(0, self.hum + random.uniform(-0.4, 0.4)))
            ts = now_iso()
            self.mqtt.publish(f"{self.base}/telemetry", json.dumps([
                {"metric": "temperature", "value": round(self.temp, 2), "unit": "°C", "ts": ts},
                {"metric": "humidity", "value": round(self.hum, 1), "unit": "%", "ts": ts},
            ]), qos=0)

    # --------------------------------------------------------------- BLE
    @property
    def advertised(self) -> list[str]:
        return [PROV_SERVICE] if self.state == "SETUP" else []

    @property
    def services(self) -> dict[str, list[str]]:
        return {PROV_SERVICE: [WIFI_PROVISION, PROV_STATUS],
                DIS: [MANUFACTURER, MODEL, SERIAL, FIRMWARE]}

    def read(self, char: str) -> bytes:
        return {MANUFACTURER: b"MIoT Lab", MODEL: self.model.encode(),
                SERIAL: self.device_id.encode(), FIRMWARE: b"2.0.0-sim"}[char]

    async def provision(self, message: bytes, status) -> None:
        """Сообщение WiFiProvision собрано из кадров → весь сценарий настройки."""
        if self.state not in ("SETUP",):
            await status("e:bad_request")
            return
        try:
            clear, counter = self.env.open(message, APP_TO_DEVICE)
        except PermissionError as e:
            log(f"credentials отклонены: {e} (открытый текст или чужой ключ)")
            await status("e:bad_auth")
            return
        if counter is None or counter <= self.last_counter:
            log(f"REPLAY: counter {counter} <= {self.last_counter}")
            await status("e:replay")
            return
        self.last_counter = counter
        try:
            creds = json.loads(clear)
            ssid, psk, pop = str(creds["ssid"]), str(creds["psk"]), str(creds["pop"])
        except (KeyError, ValueError, TypeError):
            await status("e:bad_request")
            return
        log(f"credentials получены (зашифрованы, {len(message)} байт): ssid={ssid!r}, "
            f"psk={'*' * len(psk)}")
        self.state = "CONNECTING"
        await status("connecting")
        await asyncio.sleep(self.a.wifi_delay)
        ap = next((x for x in self.aps if x.ssid == ssid and x.band < 5), None)
        if ap is None:
            log(f"сеть {ssid!r} не найдена в диапазоне 2.4 ГГц")
            self.state = "SETUP"
            await status("e:ap_not_found")
            return
        if ap.psk != psk:
            log("неверный пароль Wi-Fi (4-way handshake failed)")
            self.state = "SETUP"
            await status("e:auth_failed")
            return
        self.wifi = ap
        await status("wifi_ok")
        if not ap.internet:
            await asyncio.sleep(2.0)
            log("DHCP ок, но DNS/брокер недоступны: нет интернета")
            self.state = "SETUP"
            await status("e:no_internet")
            return
        self.pop = pop
        ok = await asyncio.get_running_loop().run_in_executor(None, self.go_online_unclaimed)
        if not ok:
            self.state = "SETUP"
            await status("e:mqtt_failed")
            return
        if self.state == "CONNECTING":
            self.state = "UNCLAIMED"
        await status("mqtt_ok")


async def serve(dev: Device, a) -> None:
    async def handle(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        mtu, subs = 23, set()
        rx = Reassembler()

        def send(obj: dict):
            writer.write((json.dumps(obj) + "\n").encode())

        async def status(code: str):
            data = code.encode()
            assert len(data) <= 20
            log(f"notify ProvStatus: {code}")
            if PROV_STATUS in subs:
                send({"op": "notify", "char": PROV_STATUS, "value": data.hex()})
                await writer.drain()

        send({"op": "hello", "name": dev.name, "rssi": a.rssi, "adv": dev.advertised,
              "services": dev.services})
        tasks: set[asyncio.Task] = set()
        try:
            async for line in reader:
                try:
                    m = json.loads(line)
                except json.JSONDecodeError:
                    continue
                op, rid, char = m.get("op"), m.get("id"), str(m.get("char", "")).lower()
                try:
                    if op == "mtu":
                        mtu = max(23, min(int(m.get("mtu", 23)), a.max_mtu))
                        send({"op": "res", "id": rid, "ok": True, "mtu": mtu})
                    elif op == "read":
                        send({"op": "res", "id": rid, "ok": True, "value": dev.read(char).hex()})
                    elif op == "subscribe":
                        subs.add(char)
                        send({"op": "res", "id": rid, "ok": True})
                    elif op == "write":
                        value = bytes.fromhex(m.get("value", ""))
                        if len(value) > mtu - 3:
                            raise ValueError(f"{len(value)} bytes > MTU-3 ({mtu - 3})")
                        if char != WIFI_PROVISION:
                            raise ValueError("characteristic is not writable")
                        message = rx.add(value)
                        send({"op": "res", "id": rid, "ok": True})
                        if message is not None:
                            t = asyncio.create_task(dev.provision(message, status))
                            tasks.add(t)
                            t.add_done_callback(tasks.discard)
                    else:
                        send({"op": "res", "id": rid, "ok": False, "err": "unknown op"})
                except (KeyError, ValueError) as e:
                    rx.reset()
                    send({"op": "res", "id": rid, "ok": False, "err": str(e)})
                await writer.drain()
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            writer.close()

    server = await asyncio.start_server(handle, a.bind, a.port)
    log(f"{dev.name}: GATT-over-TCP {a.bind}:{a.port}, max MTU {a.max_mtu}; "
        f"device_id {dev.device_id}, модель {dev.model}")
    log("сети: " + ", ".join(f"{x.ssid}({x.band:g} ГГц{'' if x.internet else ', без интернета'})"
                             for x in dev.aps))
    async with server:
        await server.serve_forever()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--qr", required=True, help="строка QR от scripts/make_device.py")
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8767)
    ap.add_argument("--rssi", type=int, default=-52)
    ap.add_argument("--max-mtu", type=int, default=23, help="23 — фрагментация обязательна")
    ap.add_argument("--mqtt-host", default="localhost")
    ap.add_argument("--mqtt-port", type=int, default=int(os.environ.get("MQTT_PORT", 1883)))
    ap.add_argument("--user", default="simulator")
    ap.add_argument("--password", default="simulator-pass")
    ap.add_argument("--ap", action="append", help="ssid:psk:band[:nointernet] (повторяемый)")
    ap.add_argument("--wifi-delay", type=float, default=1.5, help="время ассоциации с AP, с")
    ap.add_argument("--interval", type=float, default=10, help="интервал телеметрии по умолчанию")
    ap.add_argument("--min-interval", type=float, default=2,
                    help="меньше — устройство отклоняет конфигурацию")
    ap.add_argument("--config-delay", type=float, default=0.8, help="время применения настройки")
    ap.add_argument("--reject-config", action="store_true", help="отклонять любую конфигурацию")
    ap.add_argument("--no-hello", action="store_true",
                    help="выйти в Wi-Fi, но не сообщить backend (таймаут claim 90 с)")
    a = ap.parse_args()
    try:
        dev = Device(a)
    except ValueError as e:
        sys.exit(f"QR не распознан: {e}")
    threading.Thread(target=dev.telemetry_loop, daemon=True).start()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        asyncio.run(serve(dev, a))
    except (KeyboardInterrupt, SystemExit):
        dev._disconnect(offline=True)


if __name__ == "__main__":
    main()

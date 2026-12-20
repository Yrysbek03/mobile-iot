#!/usr/bin/env python3
"""Lab 8: виртуальная BLE-периферия с GATT-профилем курса.

Профиль (тот же, что в mobile/lib/features/ble/domain/gatt_profile.dart):
  0x181A Environmental Sensing: 0x2A6E Temperature [notify, sint16 LE ×0.01 °C]
                                0x2A6F Humidity    [notify, uint16 LE ×0.01 %]
  0x180F Battery:               0x2A19 Level       [read, uint8]
  0x180A Device Information:    0x2A29/24/25/26    [read, UTF-8]
  6e400001-…:                   …0002 Command      [write]   кадры + конверт
                                …0003 Result       [notify]  кадры + конверт

Два транспорта:
  --transport tcp  (по умолчанию) «GATT поверх TCP», JSON-строки. Для
                   Android-эмулятора, где Bluetooth нет: приложение запускается
                   с --dart-define=BLE=sim и ходит на 10.0.2.2:8766.
                   Проверяет протокол, декодирование, MTU/фрагментацию,
                   шифрование — но НЕ радио (реклама, RSSI, помехи).
  --transport ble  настоящий GATT-сервер через `bless` (macOS / Linux+BlueZ)
                   для физического телефона: pip install bless

pip install cryptography            # AES-GCM для команд
python simulator/ble_peripheral.py --serial lab-dev-1
"""
import argparse
import asyncio
import json
import random
import struct
import sys
import time

try:
    from cryptography.exceptions import InvalidTag
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
except ImportError:  # без шифрования работать можно только с --no-key
    AESGCM = None
    InvalidTag = Exception


def sig(short: int) -> str:
    return f"0000{short:04x}-0000-1000-8000-00805f9b34fb"


ENV_SERVICE, TEMP, HUM = sig(0x181A), sig(0x2A6E), sig(0x2A6F)
BATTERY_SERVICE, BATTERY = sig(0x180F), sig(0x2A19)
DIS, MODEL, SERIAL, FIRMWARE, MANUFACTURER = (
    sig(0x180A), sig(0x2A24), sig(0x2A25), sig(0x2A26), sig(0x2A29))
CMD_SERVICE = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
CMD_RX = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"
RESULT_TX = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"

DEMO_KEY = bytes(range(32)).hex()   # учебный ключ стенда (= Env.bleDemoKeyHex)

APP_TO_DEVICE, DEVICE_TO_APP = 0x01, 0x02
FIRST, LAST = 0x80, 0x40


# ----------------------------------------------------------------- кадры
def split(message: bytes, mtu: int) -> list[bytes]:
    """Фрагментация под ATT MTU: в записи помещается mtu-3 байта."""
    room, frames, offset, seq = mtu - 3, [], 0, 0
    while True:
        first = seq == 0
        header = 3 if first else 1
        chunk = message[offset:offset + room - header]
        offset += len(chunk)
        last = offset >= len(message)
        flags = (FIRST if first else 0) | (LAST if last else 0) | (seq & 0x3F)
        head = bytes([flags]) + (struct.pack("<H", len(message)) if first else b"")
        frames.append(head + chunk)
        seq += 1
        if last:
            return frames


class Reassembler:
    def __init__(self):
        self.reset()

    def reset(self):
        self.buf, self.expected, self.total = b"", 0, -1

    def add(self, frame: bytes) -> bytes | None:
        if not frame:
            raise ValueError("empty frame")
        flags, seq = frame[0], frame[0] & 0x3F
        if flags & FIRST:
            self.reset()
            self.total = struct.unpack("<H", frame[1:3])[0]
            self.buf = frame[3:]
        else:
            if self.total < 0 or seq != self.expected:
                self.reset()
                raise ValueError("frame out of order")
            self.buf += frame[1:]
        self.expected = seq + 1
        if not flags & LAST:
            return None
        out, total = self.buf, self.total
        self.reset()
        if len(out) != total:
            raise ValueError("length mismatch")
        return out


# ----------------------------------------------------------------- конверт
class Envelope:
    """[0x00][plain] или [0x01][counter u32 LE][AES-256-GCM ciphertext+tag].
    nonce = [direction][0×7][counter], AAD = [0x01][direction][counter]."""

    def __init__(self, key_hex: str | None):
        self.aes = AESGCM(bytes.fromhex(key_hex)) if key_hex else None

    @staticmethod
    def _nonce(direction: int, counter: int) -> bytes:
        return bytes([direction]) + bytes(7) + struct.pack("<I", counter)

    @staticmethod
    def _aad(direction: int, counter: int) -> bytes:
        return bytes([0x01, direction]) + struct.pack("<I", counter)

    def seal(self, payload: bytes, direction: int, counter: int) -> bytes:
        if self.aes is None:
            return b"\x00" + payload
        ct = self.aes.encrypt(self._nonce(direction, counter), payload,
                              self._aad(direction, counter))
        return b"\x01" + struct.pack("<I", counter) + ct

    def open(self, data: bytes, direction: int) -> tuple[bytes, int | None]:
        if data[:1] == b"\x00":
            if self.aes is not None:
                raise PermissionError("encryption_required")
            return data[1:], None
        if data[:1] != b"\x01" or self.aes is None:
            raise PermissionError("bad_auth")
        counter = struct.unpack("<I", data[1:5])[0]
        try:
            return self.aes.decrypt(self._nonce(direction, counter), data[5:],
                                    self._aad(direction, counter)), counter
        except InvalidTag:
            raise PermissionError("bad_auth") from None


# ----------------------------------------------------------------- устройство
class Peripheral:
    def __init__(self, a):
        self.a = a
        self.temp, self.hum, self.battery = 22.5, 41.0, 87
        self.relay = False
        self.env = Envelope(None if a.no_key else a.key_hex)
        self.last_counter = 0          # защита от replay
        self.tx_counter = int(time.time())
        self.rx = Reassembler()

    @property
    def services(self) -> dict[str, list[str]]:
        return {
            ENV_SERVICE: [TEMP, HUM],
            BATTERY_SERVICE: [BATTERY],
            DIS: [MANUFACTURER, MODEL, SERIAL, FIRMWARE],
            CMD_SERVICE: [CMD_RX, RESULT_TX],
        }

    def step(self):
        self.temp = max(-40.0, min(85.0, self.temp + random.uniform(-0.1, 0.1)))
        self.hum = max(0.0, min(100.0, self.hum + random.uniform(-0.3, 0.3)))

    def read(self, char: str) -> bytes:
        return {
            # sint16 / uint16, LITTLE-endian, шаг 0.01 — как в спецификации SIG
            TEMP: struct.pack("<h", round(self.temp * 100)),
            HUM: struct.pack("<H", round(self.hum * 100)),
            BATTERY: bytes([self.battery]),
            MANUFACTURER: b"MIoT Lab",
            MODEL: b"ENV-1",
            SERIAL: self.a.serial.encode(),
            FIRMWARE: b"1.4.2-sim",
        }[char]

    def on_command(self, frame: bytes) -> bytes | None:
        """Кадр команды -> готовый (запечатанный) ответ или None, если ждём ещё кадры."""
        message = self.rx.add(frame)
        if message is None:
            return None
        result = self._execute(message)
        self.tx_counter += 1
        return self.env.seal(json.dumps(result).encode(), DEVICE_TO_APP, self.tx_counter)

    def _execute(self, message: bytes) -> dict:
        try:
            payload, counter = self.env.open(message, APP_TO_DEVICE)
        except PermissionError as e:
            print(f"[cmd] отклонено: {e}")
            return {"id": "", "ok": False, "err": str(e)}
        cmd = json.loads(payload)
        cid = str(cmd.get("id", ""))
        if counter is not None:
            if counter <= self.last_counter:
                print(f"[cmd] {cid}: REPLAY (counter {counter} <= {self.last_counter})")
                return {"id": cid, "ok": False, "err": "replay"}
            self.last_counter = counter
        time.sleep(self.a.exec_ms / 1000)
        if cmd.get("name") == "relay" and isinstance(cmd.get("on"), bool):
            self.relay = cmd["on"]
            print(f"[cmd] {cid}: реле -> {'ВКЛ' if self.relay else 'ВЫКЛ'}")
            return {"id": cid, "ok": True, "on": self.relay}
        return {"id": cid, "ok": False, "err": "unknown_command"}


# ----------------------------------------------------------------- TCP-мост
async def serve_tcp(p: Peripheral, a) -> None:
    async def handle(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        peer = writer.get_extra_info("peername")
        mtu, subs = 23, set()

        def send(obj: dict):
            writer.write((json.dumps(obj) + "\n").encode())

        send({"op": "hello", "name": a.name, "rssi": a.rssi,
              "adv": [ENV_SERVICE], "services": p.services})

        async def notifier():
            while True:
                await asyncio.sleep(a.notify_sec)
                p.step()
                for char in (TEMP, HUM):
                    if char in subs:
                        send({"op": "notify", "char": char, "value": p.read(char).hex()})
                await writer.drain()

        task = asyncio.create_task(notifier())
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
                        send({"op": "res", "id": rid, "ok": True, "value": p.read(char).hex()})
                    elif op == "subscribe":
                        subs.add(char)           # = запись 0x0001 в CCCD
                        send({"op": "res", "id": rid, "ok": True})
                    elif op == "write":
                        value = bytes.fromhex(m.get("value", ""))
                        if len(value) > mtu - 3:
                            raise ValueError(f"{len(value)} bytes > MTU-3 ({mtu - 3})")
                        if char != CMD_RX:
                            raise ValueError("characteristic is not writable")
                        answer = p.on_command(value)
                        send({"op": "res", "id": rid, "ok": True})
                        if answer is not None and RESULT_TX in subs:
                            for f in split(answer, mtu):
                                send({"op": "notify", "char": RESULT_TX, "value": f.hex()})
                    else:
                        send({"op": "res", "id": rid, "ok": False, "err": "unknown op"})
                except (KeyError, ValueError) as e:
                    send({"op": "res", "id": rid, "ok": False, "err": str(e)})
                await writer.drain()
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            task.cancel()
            writer.close()
            if subs:
                print(f"[tcp] {peer} отключился")

    server = await asyncio.start_server(handle, a.bind, a.port)
    print(f"GATT-over-TCP: {a.bind}:{a.port}, имя {a.name}, серийный {a.serial}, "
          f"max MTU {a.max_mtu}, команды {'AES-GCM' if p.env.aes else 'БЕЗ шифрования'}")
    async with server:
        await server.serve_forever()


# ----------------------------------------------------------------- bless
async def serve_ble(p: Peripheral, a) -> None:
    try:
        from bless import (BlessServer, GATTAttributePermissions,
                           GATTCharacteristicProperties as Prop)
    except ImportError:
        sys.exit("нужен пакет bless: pip install bless (macOS или Linux + BlueZ)")

    server = BlessServer(name=a.name)
    readable = GATTAttributePermissions.readable

    def on_write(characteristic, value, **_):
        if str(characteristic.uuid).lower() != CMD_RX:
            return
        try:
            answer = p.on_command(bytes(value))
        except ValueError as e:
            print("[cmd] кадр отброшен:", e)
            return
        if answer is not None:
            # MTU здесь неизвестен — режем под минимальный 23
            for f in split(answer, 23):
                server.get_characteristic(RESULT_TX).value = bytearray(f)
                server.update_value(CMD_SERVICE, RESULT_TX)

    server.read_request_func = lambda c, **_: c.value
    server.write_request_func = on_write
    for service, chars in p.services.items():
        await server.add_new_service(service)
        for c in chars:
            if c in (TEMP, HUM, RESULT_TX):
                props, perm = Prop.read | Prop.notify, readable
            elif c == CMD_RX:
                props, perm = Prop.write, GATTAttributePermissions.writeable
            else:
                props, perm = Prop.read, readable
            initial = None if c in (CMD_RX, RESULT_TX) else bytearray(p.read(c))
            await server.add_new_characteristic(service, c, props, initial, perm)
    await server.start()
    print(f"BLE: реклама как {a.name} (сервис 0x181A). Ctrl+C — остановить.")
    try:
        while True:
            await asyncio.sleep(a.notify_sec)
            p.step()
            for c in (TEMP, HUM):
                server.get_characteristic(c).value = bytearray(p.read(c))
                server.update_value(ENV_SERVICE, c)
    finally:
        await server.stop()


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--transport", choices=["tcp", "ble"], default="tcp")
    ap.add_argument("--name", default="MIoT-EnvSensor")
    ap.add_argument("--serial", default="MIOT-ENV-0001", help="Device Information: Serial Number")
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8766)
    ap.add_argument("--rssi", type=int, default=-58, help="RSSI, который сообщает TCP-мост")
    ap.add_argument("--max-mtu", type=int, default=247, help="23 — проверить фрагментацию")
    ap.add_argument("--notify-sec", type=float, default=1.0)
    ap.add_argument("--exec-ms", type=int, default=40, help="время исполнения команды")
    ap.add_argument("--key-hex", default=DEMO_KEY, help="ключ AES-256 для команд")
    ap.add_argument("--no-key", action="store_true", help="принимать открытые команды")
    a = ap.parse_args()
    if not a.no_key and AESGCM is None:
        sys.exit("нужен пакет cryptography: pip install cryptography (или --no-key)")
    p = Peripheral(a)
    try:
        asyncio.run(serve_ble(p, a) if a.transport == "ble" else serve_tcp(p, a))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

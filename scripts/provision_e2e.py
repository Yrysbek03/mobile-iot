#!/usr/bin/env python3
"""Lab 10: сквозная проверка provisioning без телефона — скрипт играет роль
приложения (BLE через GATT-over-TCP, REST как у мобильного клиента).

Каждый сценарий запускает свежее устройство (make_device → provisionable_device)
и проверяет ответ системы. Итог и замеры — в stdout (run.sh пишет в
docs/lab10/e2e.txt).

  .venv/bin/python scripts/provision_e2e.py            # все сценарии
  .venv/bin/python scripts/provision_e2e.py --runs 5   # + 5 замеров полного цикла
"""
import argparse
import json
import os
import secrets
import socket
import statistics
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "simulator"))
from ble_peripheral import APP_TO_DEVICE, Envelope, split  # noqa: E402
from provisionable_device import (PROV_SERVICE, PROV_STATUS, WIFI_PROVISION,  # noqa: E402
                                  derive_key, parse_qr)

PY = sys.executable
API = os.environ.get("API", "http://localhost:8000")
def _mqtt_port() -> str:
    """Порт брокера на хосте — как его опубликовал docker (у стенда бывает 1884)."""
    if os.environ.get("MQTT_PORT"):
        return os.environ["MQTT_PORT"]
    out = subprocess.run(["docker", "port", "miot-mosquitto", "1883/tcp"],
                         capture_output=True, text=True).stdout
    return out.split(":")[-1].split()[0] if out.strip() else "1883"


MQTT_PORT = _mqtt_port()
PORT = 8797                       # не мешаем устройству на 8767, с которым работает эмулятор


# ------------------------------------------------------------------ HTTP
def http(method: str, path: str, token: str | None = None, body=None, factory=False):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if factory:
        headers["X-Factory-Token"] = "factory-dev-only"
    req = urllib.request.Request(API + path, method=method, headers=headers,
                                 data=None if body is None else json.dumps(body).encode())
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except json.JSONDecodeError:
            return e.code, raw.decode(errors="replace")


def login(email: str, password: str) -> str:
    code, body = http("POST", "/api/v1/auth/login", body={"email": email, "password": password})
    assert code == 200, (code, body)
    return body["access_token"]


def manufacture(ttl_minutes: int = 60) -> str:
    code, body = http("POST", "/api/v1/factory/devices", body={"ttl_minutes": ttl_minutes},
                      factory=True)
    assert code == 201, (code, body)
    return body["qr_payload"]


# ------------------------------------------------------------------ «BLE»
class Gatt:
    def __init__(self, port: int):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.f = self.s.makefile("rwb")
        self.id = 0
        self.notifications: list[str] = []
        self.hello = self._line()

    def _line(self) -> dict:
        line = self.f.readline()
        if not line:
            raise ConnectionError("closed")
        return json.loads(line)

    def call(self, **req) -> dict:
        self.id += 1
        self.f.write((json.dumps({**req, "id": self.id}) + "\n").encode())
        self.f.flush()
        while True:
            m = self._line()
            if m.get("op") == "notify":
                self.notifications.append(bytes.fromhex(m["value"]).decode())
            elif m.get("id") == self.id:
                if not m.get("ok"):
                    raise RuntimeError(m.get("err"))
                return m

    def wait_status(self, timeout: float) -> str:
        """Ждать финальный статус provisioning (mqtt_ok или e:*)."""
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            while self.notifications:
                code = self.notifications.pop(0)
                if code == "mqtt_ok" or code.startswith("e:"):
                    return code
            self.s.settimeout(max(0.1, end - time.monotonic()))
            try:
                m = self._line()
            except (socket.timeout, TimeoutError):
                break
            if m.get("op") == "notify":
                self.notifications.append(bytes.fromhex(m["value"]).decode())
        return "timeout"

    def close(self):
        self.s.close()


_last_counter = 0


def next_counter() -> int:
    """Счётчик анти-replay строго растёт: два сообщения в одну секунду (неверный пароль →
    сразу повтор) с int(time.time()) получали одинаковый счётчик и отклонялись как e:replay."""
    global _last_counter
    _last_counter = max(_last_counter + 1, int(time.time()))
    return _last_counter


def send_credentials(port: int, qr: str, ssid: str, psk: str, pop: str,
                     encrypt: bool = True) -> tuple[str, int]:
    device_id, secret, _ = parse_qr(qr)
    g = Gatt(port)
    assert PROV_SERVICE in g.hello["adv"], g.hello
    g.call(op="subscribe", char=PROV_STATUS)
    env = Envelope(derive_key(secret, device_id) if encrypt else None)
    body = json.dumps({"ssid": ssid, "psk": psk, "pop": pop}).encode()
    sealed = env.seal(body, APP_TO_DEVICE, next_counter())
    frames = split(sealed, 23)             # MTU не согласуем: 20 байт на запись
    for fr in frames:
        g.call(op="write", char=WIFI_PROVISION, value=fr.hex())
    code = g.wait_status(30)
    g.close()
    return code, len(frames)


class DeviceProc:
    alive: list["DeviceProc"] = []

    def __init__(self, qr: str, *extra: str):
        try:   # порт должен быть свободен: иначе ответит устройство прошлого прогона
            socket.create_connection(("127.0.0.1", PORT), timeout=0.2).close()
            raise RuntimeError(f"порт {PORT} занят — остановите старое устройство")
        except OSError:
            pass
        DeviceProc.alive.append(self)
        self.p = subprocess.Popen(
            [PY, "-u", str(ROOT / "simulator" / "provisionable_device.py"), "--qr", qr,
             "--port", str(PORT), "--mqtt-port", MQTT_PORT, "--wifi-delay", "0.8", *extra],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", PORT), timeout=0.2).close()
                return
            except OSError:
                time.sleep(0.1)
        raise RuntimeError("устройство не запустилось")

    def stop(self) -> str:
        self.p.terminate()
        try:
            out, _ = self.p.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            self.p.kill()
            out, _ = self.p.communicate()
        return out


def claim(token: str, qr: str, pop: str, retry_until: float = 0, **extra):
    device_id, secret, _ = parse_qr(qr)
    attempts = 0
    while True:
        attempts += 1
        code, body = http("POST", "/api/v1/devices/claim", token,
                          {"device_id": device_id, "claim_secret": secret, "pop": pop, **extra})
        detail = body.get("detail", {}) if isinstance(body, dict) else {}
        if code == 409 and detail.get("code") == "device_offline" and time.monotonic() < retry_until:
            time.sleep(1.0)
            continue
        return code, body, attempts


def wait_sync(token: str, device_id: str, want: str, timeout: float) -> tuple[str, float, dict]:
    t0 = time.monotonic()
    state = {}
    while time.monotonic() - t0 < timeout:
        _, state = http("GET", f"/api/v1/devices/{device_id}/config", token)
        if state.get("sync") == want:
            break
        time.sleep(0.2)
    return state.get("sync"), time.monotonic() - t0, state


# ------------------------------------------------------------------ сценарии
RESULTS: list[tuple[str, bool, str]] = []


def check(name: str, ok: bool, info: str = "") -> None:
    RESULTS.append((name, ok, info))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {info}", flush=True)


def full_cycle(token: str, **claim_extra) -> tuple[float, dict, str, DeviceProc]:
    """Полный цикл, как в приложении: QR → BLE → online → claim. Возвращает
    время, устройство, pop и процесс (его останавливает вызывающий)."""
    qr = manufacture()
    dev = DeviceProc(qr)
    t0 = time.monotonic()
    pop = secrets.token_hex(16)
    status, frames = send_credentials(PORT, qr, "MIoT-Lab", "miot-lab-2g", pop)
    assert status == "mqtt_ok", status
    code, body, attempts = claim(token, qr, pop, retry_until=time.monotonic() + 90, **claim_extra)
    elapsed = time.monotonic() - t0
    assert code == 201, (code, body)
    body["_frames"], body["_attempts"], body["_qr"] = frames, attempts, qr
    return elapsed, body, pop, dev


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=0, help="замеры полного цикла")
    a = ap.parse_args()

    demo = login("demo@miot.local", "demo12345")
    other = login("other@miot.local", "other12345")

    # 1. счастливый путь + конфигурация
    elapsed, dev_body, pop, dev = full_cycle(demo, name="Кухня, климат", room="Кухня")
    did = dev_body["id"]
    check("happy path: QR → BLE(AES-GCM, MTU 23) → claim 201", True,
          f"{elapsed:.2f} с, кадров {dev_body['_frames']}, попыток claim {dev_body['_attempts']}")
    code, lst = http("GET", "/api/v1/devices", demo)
    check("устройство появилось в списке", any(d["id"] == did for d in lst["items"]),
          f"name={dev_body['name']!r} room={dev_body.get('room')!r}")

    sync, t, st = wait_sync(demo, did, "synced", 15)
    check("начальная конфигурация применена (reported v1)", sync == "synced",
          f"{t:.2f} с, reported={st.get('reported')}")
    code, st = http("PATCH", f"/api/v1/devices/{did}/config", demo, {"telemetry_interval": 5})
    check("PATCH config → applying", code == 200 and st["sync"] == "applying",
          f"desired v{st['desired'].get('version')}")
    sync, t_apply, st = wait_sync(demo, did, "synced", 15)
    check("config/reported подтвердил v2 → synced", sync == "synced",
          f"время применения {t_apply:.2f} с")
    code, st = http("PATCH", f"/api/v1/devices/{did}/config", demo, {"telemetry_interval": 1})
    sync, t, st = wait_sync(demo, did, "rejected", 15)
    check("устройство отклонило interval=1 → rejected", sync == "rejected",
          f"reason={st.get('reason')}")
    code, st = http("PATCH", f"/api/v1/devices/{did}/config", demo,
                    {"threshold_low": 30, "threshold_high": 20})
    check("пороги low ≥ high → 422 до отправки устройству", code == 422,
          json.dumps(st.get("detail"), ensure_ascii=False))

    # повтор claim тем же пользователем — идемпотентно
    code, body, _ = claim(demo, dev_body["_qr"], pop)
    check("повторный claim тем же аккаунтом → 200 (идемпотентно)", code == 200, f"HTTP {code}")
    # 3. уже привязано к другому аккаунту
    code, body, _ = claim(other, dev_body["_qr"], secrets.token_hex(16))
    check("сценарий 3: чужой аккаунт → 409 already_claimed",
          code == 409 and body["detail"]["code"] == "already_claimed", f"HTTP {code}")

    # устройство выключили → queued
    dev.stop()
    time.sleep(1.0)
    code, st = http("PATCH", f"/api/v1/devices/{did}/config", demo, {"telemetry_interval": 7})
    check("устройство offline → queued («будет применено при подключении»)",
          st.get("sync") == "queued", f"online={st.get('online')}")

    # unclaim → код передачи; наклейка больше не работает
    code, un = http("DELETE", f"/api/v1/devices/{did}/claim", demo)
    check("unclaim → 200 + код передачи (TTL 24 ч)", code == 200 and un["transfer_qr"].startswith("MIOT:1|"),
          f"до {un.get('transfer_expires_at')}")
    code, lst = http("GET", "/api/v1/devices", demo)
    check("после unclaim устройства нет в списке", all(d["id"] != did for d in lst["items"]))
    code, body, _ = claim(other, dev_body["_qr"], secrets.token_hex(16))
    check("старый секрет с наклейки после unclaim → 403", code == 403, f"HTTP {code}")
    dev2 = DeviceProc(un["transfer_qr"])
    pop2 = secrets.token_hex(16)
    status, _ = send_credentials(PORT, un["transfer_qr"], "MIoT-Lab", "miot-lab-2g", pop2)
    code, body, _ = claim(other, un["transfer_qr"], pop2, retry_until=time.monotonic() + 30)
    check("новый владелец привязал по коду передачи → 201", code == 201, f"HTTP {code}")
    code, tel = http("GET", f"/api/v1/devices/{did}/telemetry?limit=10", other)
    old = [p for p in tel.get("items", []) if p["ts"] < body.get("claimed_at", "")]
    check("история прежнего владельца не видна новому", not old, f"старых точек {len(old)}")
    code, audit = http("GET", f"/api/v1/devices/{did}/audit", other)
    actions = [e["action"] for e in audit][::-1]
    check("аудит-лог claim/unclaim", {"manufactured", "claim_success", "unclaim"} <= set(actions),
          " → ".join(actions))
    dev2.stop()

    # 1, 2, 5: ошибки Wi-Fi
    for name, ssid, psk, want in (
        ("сценарий 1: неверный пароль Wi-Fi", "MIoT-Lab", "wrong-pass", "e:auth_failed"),
        ("сценарий 2: сеть 5 ГГц", "MIoT-Lab-5G", "miot-lab-5g", "e:ap_not_found"),
        ("сценарий 5: Wi-Fi есть, интернета нет", "MIoT-NoInternet", "miot-lab-2g", "e:no_internet"),
    ):
        qr = manufacture()
        d = DeviceProc(qr)
        status, _ = send_credentials(PORT, qr, ssid, psk, secrets.token_hex(16))
        ok = status == want
        if want == "e:auth_failed" and ok:   # после ошибки можно повторить с верным паролем
            pop = secrets.token_hex(16)
            status2, _ = send_credentials(PORT, qr, "MIoT-Lab", "miot-lab-2g", pop)
            ok = status2 == "mqtt_ok"
            status += f", повтор с верным паролем → {status2}"
        check(name, ok, status)
        d.stop()

    # открытый текст отклоняется
    qr = manufacture()
    d = DeviceProc(qr)
    status, _ = send_credentials(PORT, qr, "MIoT-Lab", "miot-lab-2g", secrets.token_hex(16),
                                 encrypt=False)
    check("Wi-Fi пароль открытым текстом устройство не принимает", status == "e:bad_auth", status)
    # украденный QR: секрет верный, pop чужой → устройство «не в сети» для злоумышленника
    pop = secrets.token_hex(16)
    send_credentials(PORT, qr, "MIoT-Lab", "miot-lab-2g", pop)
    code, body, _ = claim(other, qr, secrets.token_hex(16))
    check("фото QR без доступа к устройству (чужой pop) → 409 device_offline",
          code == 409 and body["detail"]["code"] == "device_offline", f"HTTP {code}")
    code, body, _ = claim(demo, qr, pop)
    check("…а настоящий владелец с верным pop → 201", code == 201, f"HTTP {code}")
    d.stop()

    # 4. истёкший код
    qr = manufacture(ttl_minutes=0)
    d = DeviceProc(qr)
    pop = secrets.token_hex(16)
    send_credentials(PORT, qr, "MIoT-Lab", "miot-lab-2g", pop)
    code, body, _ = claim(demo, qr, pop, retry_until=time.monotonic() + 10)
    check("сценарий 4: claim_secret истёк → 410 claim_expired",
          code == 410 and body["detail"]["code"] == "claim_expired", f"HTTP {code}")
    d.stop()

    # устройство не вышло на связь (Wi-Fi ок, hello не дошёл) — клиент упирается в таймаут
    qr = manufacture()
    d = DeviceProc(qr, "--no-hello")
    pop = secrets.token_hex(16)
    status, _ = send_credentials(PORT, qr, "MIoT-Lab", "miot-lab-2g", pop)
    t0 = time.monotonic()
    code, body, attempts = claim(demo, qr, pop, retry_until=time.monotonic() + 8)
    check("устройство не вышло на связь → 409 device_offline до таймаута клиента",
          code == 409 and body["detail"]["code"] == "device_offline",
          f"{attempts} попыток за {time.monotonic() - t0:.1f} с (в приложении окно 90 с)")
    d.stop()

    # 6. BLE-устройство не найдено — приложение не находит рекламу 20 с (проверяется в Dart)
    try:
        Gatt(PORT)
        found = True
    except OSError:
        found = False
    check("сценарий 6: устройства нет в эфире — подключиться не к чему", not found,
          "таймаут скана 20 с и текст — в test/provisioning")

    if a.runs:
        times = []
        for i in range(a.runs):
            el, body, _pop, d = full_cycle(demo)
            times.append(el)
            sync, t_cfg, _ = wait_sync(demo, body["id"], "synced", 15)
            print(f"  замер {i + 1}: полный цикл {el:.2f} с; начальная конфигурация {t_cfg:.2f} с",
                  flush=True)
            d.stop()
            http("DELETE", f"/api/v1/devices/{body['id']}/claim", demo)
        print(f"ИТОГ provisioning (n={len(times)}): min {min(times):.2f} с, "
              f"медиана {statistics.median(times):.2f} с, max {max(times):.2f} с")

    # rate limit: неверные секреты (последним: счётчик живёт час)
    qr = manufacture()
    device_id, _, _ = parse_qr(qr)
    codes = []
    for _ in range(12):
        c, _b = http("POST", "/api/v1/devices/claim", other,
                     {"device_id": device_id, "claim_secret": "x" * 22, "pop": "0" * 32})
        codes.append(c)
    first = codes.index(429) if 429 in codes else -1
    check("перебор секрета: не больше 10 неудач в час → 429",
          first > 0 and set(codes[:first]) == {403} and set(codes[first:]) == {429},
          " ".join(map(str, codes)))
    # сброс счётчиков, чтобы стенд остался пригоден для ручной проверки
    subprocess.run("docker exec miot-redis sh -c \"redis-cli --scan --pattern 'rl:claim:*' "
                   "| xargs -r redis-cli del\"", shell=True, capture_output=True)

    failed = [r for r in RESULTS if not r[1]]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} сценариев прошли")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    try:
        main()
    finally:
        for d in DeviceProc.alive:
            if d.p.poll() is None:
                d.p.kill()

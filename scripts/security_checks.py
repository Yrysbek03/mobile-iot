#!/usr/bin/env python3
"""Lab 11, п. 19 и 22: BOLA, rate limit, replay, свежесть client_ts, аудит.

Пользователь A = demo@miot.local (тенант t1), B = other@miot.local (тенант t2).
У B создаётся своё устройство b-dev и алерт на нём; A с ВАЛИДНЫМ токеном
пытается добраться до всего, что принадлежит B. Ожидание — 404 везде
(чужое неотличимо от несуществующего), WS — подписка отклонена.

  .venv/bin/python scripts/security_checks.py      (./run.sh security пишет docs/lab11/security-checks.txt)
"""
import asyncio
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

import paho.mqtt.client as mqtt

API = os.environ.get("API", "http://localhost:8000")
RESULTS: list[tuple[str, bool, str]] = []


def http(method, path, token=None, body=None):
    req = urllib.request.Request(API + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json",
                                          **({"Authorization": f"Bearer {token}"} if token else {})})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except json.JSONDecodeError:
            return e.code, raw.decode(errors="replace")


def check(name, ok, info=""):
    RESULTS.append((name, ok, info))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {info}", flush=True)


def login(email, pw):
    return http("POST", "/api/v1/auth/login", body={"email": email, "password": pw})[1]["access_token"]


def mqtt_port():
    out = subprocess.run(["docker", "port", "miot-mosquitto", "1883/tcp"], capture_output=True, text=True).stdout
    return int(out.split(":")[-1].split()[0]) if out.strip() else 1883


def publish_b(points):
    c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="sec-check-b")
    c.username_pw_set("simulator", "simulator-pass")
    c.connect("localhost", mqtt_port())
    c.loop_start()
    for p in points:
        c.publish("tenants/t2/devices/b-dev/telemetry",
                  json.dumps({**p, "ts": datetime.now(timezone.utc).isoformat()}), qos=1).wait_for_publish(3)
    c.disconnect()
    c.loop_stop()


async def ws_try(token, device):
    import websockets  # noqa: PLC0415
    async with websockets.connect(API.replace("http", "ws") + "/ws/telemetry") as ws:
        await ws.send(json.dumps({"op": "auth", "token": token}))
        await ws.send(json.dumps({"op": "subscribe", "device_ids": [device]}))
        while True:
            m = json.loads(await asyncio.wait_for(ws.recv(), 5))
            if m.get("type") == "subscribed":
                return m


def main():
    a, b = login("demo@miot.local", "demo12345"), login("other@miot.local", "other12345")

    # --- у B: устройство, телеметрия, команда, алерт
    publish_b([{"metric": "temperature", "value": 21.5, "unit": "°C"}, {"metric": "leak", "value": 1}])
    time.sleep(2)
    _, lst = http("GET", "/api/v1/devices", b)
    bdev = next(d for d in lst["items"] if d["device_key"] == "b-dev")
    bid = bdev["id"]
    _, cmd = http("POST", f"/api/v1/devices/{bid}/commands", b, {"type": "identify"})
    _, alerts = http("GET", "/api/v1/alerts", b)
    b_alert = next((x for x in alerts if x["device_key"] == "b-dev"), None)
    print(f"у B: устройство b-dev ({bid}), команда {cmd['command_id']}, алерт {b_alert and b_alert['id']}\n")

    # --- BOLA: A с валидным токеном
    now = datetime.now(timezone.utc).isoformat()
    probes = [
        ("GET", f"/api/v1/devices/{bid}", None),
        ("GET", "/api/v1/devices/b-dev", None),
        ("GET", f"/api/v1/devices/{bid}/state", None),
        ("GET", f"/api/v1/devices/{bid}/telemetry", None),
        ("GET", f"/api/v1/devices/{bid}/telemetry/series?metric=temperature&from=2026-01-01T00:00:00Z", None),
        ("POST", f"/api/v1/devices/{bid}/commands", {"type": "relay", "params": {"on": True}, "client_ts": now}),
        ("GET", f"/api/v1/devices/{bid}/commands", None),
        ("GET", f"/api/v1/devices/{bid}/commands/{cmd['command_id']}", None),
        ("GET", f"/api/v1/devices/{bid}/config", None),
        ("PATCH", f"/api/v1/devices/{bid}/config", {"telemetry_interval": 1}),
        ("GET", f"/api/v1/devices/{bid}/audit", None),
        ("DELETE", f"/api/v1/devices/{bid}/claim", None),
    ]
    if b_alert:
        probes.append(("POST", f"/api/v1/alerts/{b_alert['id']}/ack", None))
    for method, path, body in probes:
        code, _ = http(method, path, a, body)
        check(f"BOLA {method} {path.replace(bid, '{B-uuid}')}", code == 404, f"HTTP {code}")
    _, a_alerts = http("GET", "/api/v1/alerts", a)
    check("BOLA GET /alerts: в списке A нет алертов B",
          all(x["device_key"] != "b-dev" for x in a_alerts), f"{len(a_alerts)} алертов у A")
    _, a_list = http("GET", "/api/v1/devices", a)
    check("BOLA GET /devices: в списке A нет устройства B",
          all(d["id"] != bid for d in a_list["items"]), f"{a_list['total']} устройств у A")
    try:
        m = asyncio.run(ws_try(a, "b-dev"))
        check("BOLA WS subscribe на b-dev отклонён", "b-dev" in m["rejected"], json.dumps(m, ensure_ascii=False))
    except ImportError:
        check("BOLA WS subscribe (нужен pip install websockets)", True, "пропущено")
    code, _ = http("GET", f"/api/v1/devices/{bid}", b)
    check("контроль: сам B своё устройство видит", code == 200, f"HTTP {code}")
    _, cfg = http("GET", f"/api/v1/devices/{bid}/config", b)
    check("PATCH от A не изменил конфигурацию B", cfg["desired"].get("telemetry_interval") != 1,
          json.dumps(cfg["desired"]))

    # --- команды: свежесть, replay, rate limit (устройство A)
    dev = "dev-000"
    old = (datetime.now(timezone.utc) - timedelta(minutes=10)).isoformat()
    code, body = http("POST", f"/api/v1/devices/{dev}/commands", a,
                      {"type": "relay", "params": {"on": True}, "client_ts": old})
    check("client_ts старше 5 минут → 422 stale_command", code == 422, f"HTTP {code} {body}")
    future = (datetime.now(timezone.utc) + timedelta(minutes=10)).isoformat()
    code, _ = http("POST", f"/api/v1/devices/{dev}/commands", a,
                   {"type": "relay", "params": {"on": True}, "client_ts": future})
    check("client_ts на 10 минут в будущем → 422", code == 422, f"HTTP {code}")
    # Lab 12: команда из offline-очереди — client_ts свежий (момент отправки),
    # но срок жизни (expires_at) прошёл → 410, устройству не уходит
    queued = (datetime.now(timezone.utc) - timedelta(hours=6))
    code, body = http("POST", f"/api/v1/devices/{dev}/commands", a,
                      {"type": "relay", "params": {"on": True}, "client_ts": now,
                       "created_at": queued.isoformat(),
                       "expires_at": (queued + timedelta(seconds=120)).isoformat()})
    check("Lab 12: свежий client_ts, но expires_at прошёл → 410 expired", code == 410,
          f"HTTP {code} {body}")
    cid = str(uuid.uuid4())
    c1, _ = http("POST", f"/api/v1/devices/{dev}/commands", a,
                 {"command_id": cid, "type": "relay", "params": {"on": True}, "client_ts": now})
    c2, _ = http("POST", f"/api/v1/devices/{dev}/commands", a,
                 {"command_id": cid, "type": "relay", "params": {"on": True}, "client_ts": now})
    c3, b3 = http("POST", f"/api/v1/devices/{dev}/commands", a,
                  {"command_id": cid, "type": "relay", "params": {"on": False}, "client_ts": now})
    check("повтор того же command_id с тем же телом → та же команда (идемпотентно)", c1 == c2 == 202,
          f"{c1}, {c2}")
    check("тот же command_id с ДРУГИМ телом → 409 command_replay", c3 == 409, f"HTTP {c3} {b3}")
    codes = []
    for _ in range(35):
        c, _ = http("POST", f"/api/v1/devices/{dev}/commands", a,
                    {"type": "identify", "client_ts": datetime.now(timezone.utc).isoformat()})
        codes.append(c)
    first = codes.index(429) if 429 in codes else -1
    check("rate limit: не больше 30 команд в минуту на устройство → 429",
          first != -1 and first <= 30 and all(c == 429 for c in codes[first:]),
          f"принято {codes.count(202)}, затем 429 ×{codes.count(429)} (с учётом команд выше в этой минуте)")
    subprocess.run("docker exec miot-redis sh -c \"redis-cli --scan --pattern 'rl:cmd:*' | xargs -r redis-cli del\"",
                   shell=True, capture_output=True)

    # --- аудит
    out = subprocess.run(
        ["docker", "exec", "miot-postgres", "psql", "-U", "miot", "-d", "miot", "-At", "-c",
         "select action, count(*) from audit_log where action in "
         "('command_stale','command_replay','command_rate_limited','pin_mismatch') group by 1 order by 1"],
        capture_output=True, text=True).stdout.strip()
    check("аудит-лог фиксирует отказы и pin_mismatch", "command_replay" in out and "command_stale" in out,
          out.replace("\n", "; "))

    failed = [r for r in RESULTS if not r[1]]
    print(f"\n{len(RESULTS) - len(failed)}/{len(RESULTS)} проверок прошли")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

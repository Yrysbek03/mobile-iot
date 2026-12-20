#!/usr/bin/env python3
"""Эксперименты Lab 4/6/7 — печатают ЧИСЛА для отчёта.

pip install "paho-mqtt>=2" websockets

  # Lab 6a: время до offline через LWT (запустите lab_device.py, затем kill -9 его)
  python scripts/experiments.py lwt --device lab-dev-1 --user mobile --password mobile-pass

  # Lab 6e: команда -> ack, 10 замеров, p50/p95 (lab_device.py должен работать)
  python scripts/experiments.py cmd-latency --device lab-dev-1 -n 10 --user backend --password backend-pass

  # Lab 4: 200 запросов подряд к API, p50/p95
  python scripts/experiments.py api-load --token <ACCESS> -n 200

  # Lab 7: 100 одновременных WS-соединений, p95 доставки (now - server_ts)
  python scripts/experiments.py ws-load --token <ACCESS> --clients 100 --devices d1,d2 --seconds 60
"""
import argparse
import asyncio
import json
import statistics
import time
import urllib.request
import uuid
from datetime import datetime, timezone


def pct(values, p):
    if not values:
        return float("nan")
    s = sorted(values)
    return s[min(len(s) - 1, round(p / 100 * (len(s) - 1)))]


def report(name, ms):
    print(f"{name}: n={len(ms)} p50={pct(ms, 50):.1f} ms p95={pct(ms, 95):.1f} ms p99={pct(ms, 99):.1f} ms "
          f"min={min(ms):.1f} max={max(ms):.1f} mean={statistics.mean(ms):.1f}")


def parse_ts(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


# ------------------------------------------------------------------ Lab 6a
import os  # noqa: E402
import signal  # noqa: E402
import subprocess  # noqa: E402
import sys  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
LAB_DEVICE = os.path.join(HERE, "..", "simulator", "lab_device.py")


def ts():
    return datetime.now().strftime("%H:%M:%S.%f")[:-3]


def spawn_device(a, keepalive):
    """Запускает виртуальное устройство lab_device.py отдельным процессом."""
    dev_pass = a.dev_password or f"dev-{a.device}-pass"
    cmd = [sys.executable, "-u", LAB_DEVICE, "--id", a.device, "--tenant", a.tenant,
           "--host", a.host, "--port", str(a.port), "--user", a.device,
           "--password", dev_pass, "--keepalive", str(keepalive), "--hz", "1"]
    return subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


class Probe:
    """Наблюдатель: подписан на status/telemetry устройства (логин backend)."""

    def __init__(self, a):
        import paho.mqtt.client as mqtt
        self.base = f"tenants/{a.tenant}/devices/{a.device}"
        self.status, self.status_at, self.last_tele = None, 0.0, 0.0
        self.c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"probe-{uuid.uuid4().hex[:6]}")
        if a.user:
            self.c.username_pw_set(a.user, a.password)
        self.c.on_message = self._on
        self.c.connect(a.host, a.port)
        self.c.subscribe(f"{self.base}/#", qos=1)
        self.c.loop_start()

    def _on(self, c, u, m):
        now = time.time()
        if m.topic.endswith("/telemetry"):
            self.last_tele = now
        elif m.topic.endswith("/status"):
            try:
                st = json.loads(m.payload).get("status")
            except Exception:  # noqa: BLE001
                st = m.payload.decode(errors="replace")
            self.status, self.status_at = st, now
            print(f"   {ts()}  status={st} retained={int(m.retain)}", flush=True)

    def wait(self, pred, timeout):
        end = time.time() + timeout
        while time.time() < end:
            if pred():
                return True
            time.sleep(0.02)
        return False

    def stop(self):
        self.c.loop_stop()
        self.c.disconnect()


def lwt(a):
    """Два сценария обрыва связи и время до status=offline (LWT):
    1) kill -9: процесс умер, ОС закрыла TCP — брокер видит обрыв сразу;
    2) «зависание» (SIGSTOP): TCP-соединение живо, но устройство молчит —
       брокер ждёт keepalive * 1.5, потом публикует завещание (LWT)."""
    ka = a.keepalive
    print(f"== LWT-эксперимент: устройство {a.device}, keepalive={ka} с "
          f"(ожидание для «зависания» ≈ {ka * 1.5:.0f} с)", flush=True)
    probe = Probe(a)
    rows = []
    for name, sig in (("kill -9 (процесс убит, сокет закрыт ОС)", signal.SIGKILL),
                      ("SIGSTOP (устройство зависло, сеть «молчит»)", signal.SIGSTOP)):
        print(f"\n-- сценарий: {name}", flush=True)
        dev = spawn_device(a, ka)
        if not probe.wait(lambda: probe.status == "online" and time.time() - probe.last_tele < 2, 20):
            err = dev.stderr.read1(2000).decode(errors="replace") if dev.poll() is not None else ""
            print(f"   ✘ устройство не вышло в online за 20 с {err}", flush=True)
            dev.kill()
            continue
        time.sleep(2)
        t0 = time.time()
        print(f"   {ts()}  → посылаю {sig.name} процессу устройства (pid {dev.pid})", flush=True)
        os.kill(dev.pid, sig)
        ok = probe.wait(lambda: probe.status == "offline" and probe.status_at >= t0, ka * 2 + 15)
        dt = probe.status_at - t0 if ok else float("nan")
        silent = (probe.status_at - probe.last_tele) if ok else float("nan")
        print(f"   итог: offline через {dt:.1f} с после сбоя (с последней телеметрии {silent:.1f} с)"
              if ok else "   ✘ offline не пришёл", flush=True)
        rows.append((name, dt))
        if sig == signal.SIGSTOP:
            os.kill(dev.pid, signal.SIGKILL)
        dev.wait()
        probe.wait(lambda: False, 1)
    probe.stop()
    print("\n== сводка")
    for name, dt in rows:
        print(f"   {name:<46} offline через {dt:5.1f} с")
    print(f"   теория для зависания: keepalive * 1.5 = {ka * 1.5:.1f} с")


# ------------------------------------------------------------------ Lab 6e
def cmd_latency(a):
    import paho.mqtt.client as mqtt

    base = f"tenants/{a.tenant}/devices/{a.device}/commands"
    pending, results = {}, []

    # своё виртуальное устройство на время замера
    probe = Probe(a)
    dev = spawn_device(a, 10)
    if not probe.wait(lambda: probe.status == "online", 20):
        print("✘ устройство не вышло в online за 20 с")
        dev.kill()
        return
    probe.stop()

    def on_msg(c, u, m):
        d = json.loads(m.payload)
        t0 = pending.pop(d.get("command_id"), None)
        if t0:
            results.append((time.perf_counter() - t0) * 1000)

    c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"lat-{uuid.uuid4().hex[:6]}")
    if a.user:
        c.username_pw_set(a.user, a.password)
    c.on_message = on_msg
    c.connect(a.host, a.port)
    c.subscribe(f"{base}/res", qos=1)
    c.loop_start()
    time.sleep(0.5)
    print(f"== команда -> ack через MQTT, устройство {a.device} (исполнение на устройстве ~150 мс)", flush=True)
    for i in range(a.n):
        cid = str(uuid.uuid4())
        pending[cid] = time.perf_counter()
        c.publish(f"{base}/req", json.dumps({"command_id": cid, "name": "set_power",
                                             "params": {"on": i % 2 == 0}}), qos=1)
        deadline = time.time() + 15
        while cid in pending and time.time() < deadline:
            time.sleep(0.005)
        if cid in pending:
            print(f"#{i}: TIMEOUT", flush=True)
            pending.pop(cid)
        else:
            print(f"#{i + 1}: {results[-1]:.1f} ms", flush=True)
    c.loop_stop()
    dev.terminate()
    dev.wait()
    if results:
        report("команда -> ack (MQTT)", results)


# ------------------------------------------------------------------ Lab 4
def api_load(a):
    times, codes = [], {}
    for _ in range(a.n):
        req = urllib.request.Request(a.api + a.path, headers={"Authorization": f"Bearer {a.token}"})
        t0 = time.perf_counter()
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                r.read()
                codes[r.status] = codes.get(r.status, 0) + 1
        except urllib.error.HTTPError as e:
            codes[e.code] = codes.get(e.code, 0) + 1
        times.append((time.perf_counter() - t0) * 1000)
    print("коды ответов:", codes)
    report(f"GET {a.path}", times)


# ------------------------------------------------------------------ Lab 7
async def ws_client(a, lat, counts):
    import websockets

    async with websockets.connect(a.ws) as ws:
        await ws.send(json.dumps({"op": "auth", "token": a.token}))
        await ws.send(json.dumps({"op": "subscribe", "device_ids": a.devices.split(",")}))
        end = time.time() + a.seconds
        while time.time() < end:
            try:
                raw = await asyncio.wait_for(ws.recv(), timeout=max(0.1, end - time.time()))
            except asyncio.TimeoutError:
                break
            m = json.loads(raw)
            counts["bytes"] += len(raw)
            if m.get("type") == "ping":
                await ws.send(json.dumps({"op": "pong"}))
            elif m.get("type") == "telemetry" and m.get("server_ts"):
                now = datetime.now(timezone.utc)
                lat.append((now - parse_ts(m["server_ts"])).total_seconds() * 1000)


async def ws_load_async(a):
    lat, counts = [], {"bytes": 0}
    res = await asyncio.gather(*[ws_client(a, lat, counts) for _ in range(a.clients)],
                               return_exceptions=True)
    errors = [r for r in res if isinstance(r, Exception)]
    print(f"клиентов: {a.clients}, ошибок подключения: {len(errors)}, байт: {counts['bytes']}")
    if lat:
        report("доставка backend -> клиент", lat)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("cmd", choices=["lwt", "cmd-latency", "api-load", "ws-load"])
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=1883)
    p.add_argument("--user")
    p.add_argument("--password")
    p.add_argument("--tenant", default="t1")
    p.add_argument("--device", default="lab-dev-1")
    p.add_argument("-n", type=int, default=10)
    p.add_argument("--api", default="http://localhost:8000")
    p.add_argument("--path", default="/api/v1/devices")
    p.add_argument("--token", default="")
    p.add_argument("--ws", default="ws://localhost:8000/ws/telemetry")
    p.add_argument("--clients", type=int, default=100)
    p.add_argument("--devices", default="dev-000,dev-001,dev-002,dev-003,dev-004")
    p.add_argument("--seconds", type=int, default=60)
    p.add_argument("--keepalive", type=int, default=10)
    p.add_argument("--dev-password", default="")
    a = p.parse_args()
    {"lwt": lwt, "cmd-latency": cmd_latency, "api-load": api_load,
     "ws-load": lambda x: asyncio.run(ws_load_async(x))}[a.cmd](a)


if __name__ == "__main__":
    main()

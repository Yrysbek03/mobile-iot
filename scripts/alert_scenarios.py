#!/usr/bin/env python3
"""Lab 11: вызвать каждое из 4 событий rule engine на устройстве стенда.

  .venv/bin/python scripts/alert_scenarios.py threshold   # 40 с выше порога 30 °C
  .venv/bin/python scripts/alert_scenarios.py critical    # leak = 1
  .venv/bin/python scripts/alert_scenarios.py anomaly     # 35 точек нормы + выброс
  .venv/bin/python scripts/alert_scenarios.py offline     # LWT: обрыв без DISCONNECT (+ ~70 с)
  .venv/bin/python scripts/alert_scenarios.py clear       # вернуть норму (сбросить инциденты)

Устройство по умолчанию alert-dev (тенант t1): создаётся автоматически по
первому сообщению; порог 30 °C ставится через PATCH /config.
"""
import argparse
import json
import os
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timezone

import paho.mqtt.client as mqtt

API = os.environ.get("API", "http://localhost:8000")


def mqtt_port() -> int:
    if os.environ.get("MQTT_PORT"):
        return int(os.environ["MQTT_PORT"])
    out = subprocess.run(["docker", "port", "miot-mosquitto", "1883/tcp"],
                         capture_output=True, text=True).stdout
    return int(out.split(":")[-1].split()[0]) if out.strip() else 1883


def now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def api(method: str, path: str, token: str | None = None, body=None):
    req = urllib.request.Request(API + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json",
                                          **({"Authorization": f"Bearer {token}"} if token else {})})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.loads(r.read() or b"null")


class Dev:
    def __init__(self, key: str, will: bool = False):
        self.base = f"tenants/t1/devices/{key}"
        self.c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"scen-{key}")
        self.c.username_pw_set("simulator", "simulator-pass")
        if will:
            self.c.will_set(f"{self.base}/status", json.dumps({"online": False, "reason": "lwt"}),
                            qos=1, retain=True)
        self.c.connect("localhost", mqtt_port(), keepalive=5)
        self.c.loop_start()
        self.status(True)

    def status(self, online: bool):
        self.c.publish(f"{self.base}/status", json.dumps({"online": online, "ts": now()}),
                       qos=1, retain=True).wait_for_publish(3)

    def point(self, metric: str, value: float, unit: str = ""):
        self.c.publish(f"{self.base}/telemetry",
                       json.dumps({"metric": metric, "value": value, "unit": unit, "ts": now()}),
                       qos=1).wait_for_publish(3)

    def close(self):
        self.c.disconnect()
        self.c.loop_stop()


def ensure_device(key: str) -> None:
    d = Dev(key)
    d.point("temperature", 22.0, "°C")
    d.close()
    time.sleep(1.5)
    tok = api("POST", "/api/v1/auth/login", body={"email": "demo@miot.local",
                                                   "password": "demo12345"})["access_token"]
    api("PATCH", f"/api/v1/devices/{key}/config", tok,
        {"threshold_high": 30, "name": "Котельная"} if key == "alert-dev" else {"threshold_high": 30})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("scenario", choices=["threshold", "critical", "anomaly", "offline", "clear"])
    ap.add_argument("--device", default="alert-dev")
    a = ap.parse_args()
    ensure_device(a.device)
    t0 = time.time()
    if a.scenario == "offline":
        d = Dev(a.device, will=True)
        d.point("temperature", 22.0, "°C")
        print("обрыв без DISCONNECT → брокер опубликует LWT через ~1.5×keepalive (8 с), "
              "backend выждет грейс 60 с")
        d.c.loop_stop()
        d.c.socket().close()          # «выдернули питание»
        return print("ждите уведомление «не в сети» через ~70–80 с")
    d = Dev(a.device)
    if a.scenario == "threshold":
        for i in range(5):            # 40 с > delay_on 30 с
            d.point("temperature", 31.5 + i * 0.1, "°C")
            print(f"  temperature {31.5 + i * 0.1:.1f}")
            if i < 4:
                time.sleep(10)
    elif a.scenario == "critical":
        d.point("leak", 1)
        print("  leak = 1 (сработал датчик протечки)")
    elif a.scenario == "anomaly":
        for i in range(35):
            d.point("humidity", 45 + (i % 3) * 0.2, "%")
            time.sleep(0.05)
        d.point("humidity", 80.0, "%")
        print("  35 точек ~45 % → выброс 80 %")
    elif a.scenario == "clear":
        d.point("temperature", 22.0, "°C")
        d.point("leak", 0)
        print("  temperature 22, leak 0")
    time.sleep(1)
    d.close()
    print(f"готово за {time.time() - t0:.1f} с")


if __name__ == "__main__":
    sys.exit(main())

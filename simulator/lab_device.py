#!/usr/bin/env python3
"""Lab 6/7: виртуальное устройство для экспериментов.

  * телеметрия с настраиваемой частотой (--hz 20 для эксперимента Lab 7a);
  * retained status "online" + LWT "offline" (retained, QoS 1);
  * обработка команд commands/req -> commands/res по command_id;
  * ИДЕМПОТЕНТНОСТЬ: повтор команды с тем же command_id не выполняется
    второй раз (QoS 1 = «хотя бы один раз», дубли возможны);
  * --no-ack — не отвечать на команды (демонстрация timeout в UI).

pip install "paho-mqtt>=2"
python simulator/lab_device.py --id d5 --user d5 --password dev-d5-pass --hz 1
Выключить устройство «жёстко» (для LWT): kill -9 <pid> или закрыть терминал.
"""
import argparse
import json
import random
import signal
import sys
import time
from collections import OrderedDict
from datetime import datetime, timezone

import paho.mqtt.client as mqtt


def now_iso():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


class Device:
    def __init__(self, a):
        self.a = a
        self.base = f"tenants/{a.tenant}/devices/{a.id}"
        self.power_on = False
        self.executed = OrderedDict()  # command_id -> result (LRU 1000)
        self.c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=f"dev-{a.id}",
                             clean_session=True)
        if a.user:
            self.c.username_pw_set(a.user, a.password)
        if a.cafile:
            self.c.tls_set(ca_certs=a.cafile)
        # LWT: брокер опубликует "offline", если связь пропала без DISCONNECT
        self.c.will_set(f"{self.base}/status", json.dumps({"status": "offline"}), qos=1, retain=True)
        self.c.on_connect = self.on_connect
        self.c.on_message = self.on_message

    def on_connect(self, client, userdata, flags, reason_code, props=None):
        if reason_code.is_failure:
            print("connect failed:", reason_code, file=sys.stderr)
            return
        print(f"[{now_iso()}] connected as {self.a.id}")
        client.publish(f"{self.base}/status", json.dumps({"status": "online", "ts": now_iso()}),
                       qos=1, retain=True)
        client.subscribe(f"{self.base}/commands/req", qos=1)

    def on_message(self, client, userdata, msg):
        try:
            cmd = json.loads(msg.payload)
            cid = cmd["command_id"]
        except Exception as e:  # noqa: BLE001
            print("bad command:", e, file=sys.stderr)
            return
        if cid in self.executed:
            print(f"[{now_iso()}] duplicate {cid} -> НЕ выполняем повторно, повторяем ответ")
            result = self.executed[cid]
        else:
            if self.a.no_ack:
                print(f"[{now_iso()}] command {cid} received, ack suppressed (--no-ack)")
                return
            time.sleep(self.a.exec_ms / 1000)
            on = cmd.get("params", {}).get("on")
            if isinstance(on, bool):
                self.power_on = on
                result = {"command_id": cid, "status": "ok", "state": {"on": on}}
            else:
                result = {"command_id": cid, "status": "error", "message": "unknown params"}
            self.executed[cid] = result
            if len(self.executed) > 1000:
                self.executed.popitem(last=False)
            print(f"[{now_iso()}] executed {cid}: {result['status']}")
        client.publish(f"{self.base}/commands/res", json.dumps({**result, "ts": now_iso()}), qos=1)

    def run(self):
        self.c.connect(self.a.host, self.a.port, keepalive=self.a.keepalive)
        self.c.loop_start()
        period = 1.0 / self.a.hz
        temp = 22.0
        try:
            while True:
                temp += random.uniform(-0.1, 0.1)
                payload = {"metric": "temperature", "value": round(temp, 2), "unit": "°C", "ts": now_iso()}
                self.c.publish(f"{self.base}/telemetry", json.dumps(payload), qos=0, retain=False)
                if self.power_on or self.a.id.startswith("d5"):
                    p = {"metric": "power", "value": round(120 if self.power_on else 0.0, 1),
                         "unit": "W", "ts": now_iso()}
                    self.c.publish(f"{self.base}/telemetry", json.dumps(p), qos=0)
                time.sleep(period)
        except KeyboardInterrupt:
            # «чистое» выключение: status offline публикуем сами, LWT не сработает
            self.c.publish(f"{self.base}/status", json.dumps({"status": "offline"}), qos=1, retain=True)
            self.c.disconnect()
            self.c.loop_stop()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--id", default="lab-dev-1")
    p.add_argument("--tenant", default="t1")
    p.add_argument("--host", default="localhost")
    p.add_argument("--port", type=int, default=1883)
    p.add_argument("--user")
    p.add_argument("--password")
    p.add_argument("--cafile")
    p.add_argument("--hz", type=float, default=1.0)
    p.add_argument("--keepalive", type=int, default=10, help="LWT ~ keepalive*1.5")
    p.add_argument("--exec-ms", type=int, default=150)
    p.add_argument("--no-ack", action="store_true")
    a = p.parse_args()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    Device(a).run()


if __name__ == "__main__":
    main()

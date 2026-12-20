#!/usr/bin/env python3
"""Lab 11, п. 21: MQTT over TLS + mTLS + ACL на :8883.

Устройство dev-000 подключается СВОИМ клиентским сертификатом (CN=dev-000 →
username → ACL-паттерн %u) и пытается читать/писать топики dev-001.
Отказы видны в SUBACK и в журнале брокера (docs/lab11/mqtt-broker.log).
"""
import json
import ssl
import subprocess
import sys
import threading
import time

import paho.mqtt.client as mqtt

CA = "mosquitto/certs/ca.crt"
DEV = "mosquitto/certs/devices"
RESULTS = []


def check(name, ok, info=""):
    RESULTS.append(bool(ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {info}", flush=True)


def port():
    out = subprocess.run(["docker", "port", "miot-mosquitto", "8883/tcp"], capture_output=True, text=True).stdout
    return int(out.split(":")[-1].split()[0]) if out.strip() else 8883


def client(cid, cert=None, ca=CA):
    c = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=cid)
    c.tls_set(ca_certs=ca, certfile=cert and f"{DEV}/{cert}.crt", keyfile=cert and f"{DEV}/{cert}.key",
              tls_version=ssl.PROTOCOL_TLS_CLIENT)
    return c


def try_connect(c) -> str:
    done, res = threading.Event(), {}
    c.on_connect = lambda cl, u, f, rc, p=None: (res.update(rc=str(rc)), done.set())
    try:
        c.connect("localhost", port(), keepalive=10)
    except (ssl.SSLError, OSError) as e:
        return f"TLS/сокет: {type(e).__name__}: {e}"
    c.loop_start()
    done.wait(5)
    return res.get("rc", "нет CONNACK (соединение закрыто брокером)")


def main():
    # 1. без клиентского сертификата
    r = try_connect(client("no-cert"))
    check("подключение без клиентского сертификата отклонено", r != "Success", r)

    # 2. plain MQTT на 8883 (без TLS)
    p = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="plain")
    r = try_connect(p)
    check("plain MQTT на порт TLS не проходит", r != "Success", r)

    # 3. сертификат, подписанный чужим CA: самоподписанный «клиент»
    subprocess.run("openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 "
                   "-subj /CN=dev-001 -keyout /tmp/rogue.key -out /tmp/rogue.crt 2>/dev/null", shell=True)
    rogue = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="rogue")
    rogue.tls_set(ca_certs=CA, certfile="/tmp/rogue.crt", keyfile="/tmp/rogue.key")
    r = try_connect(rogue)
    check("самоподписанный сертификат с CN=dev-001 отклонён (не наш CA)", r != "Success", r)

    # 4. настоящий dev-000
    a = client("dev-000", "dev-000")
    r = try_connect(a)
    check("dev-000 со своим сертификатом подключился", r == "Success", r)
    granted = {}
    ev = threading.Event()

    def on_sub(cl, u, mid, codes, props=None):
        granted[mid] = [str(c) for c in codes]
        ev.set()

    got = []
    a.on_subscribe = on_sub
    a.on_message = lambda cl, u, m: got.append(m.topic)

    def sub(topic):
        ev.clear()
        _, mid = a.subscribe(topic, qos=1)
        ev.wait(3)
        return granted.get(mid, ["нет SUBACK"])[0]

    own = sub("tenants/t1/devices/dev-000/commands/req")
    check("dev-000 подписан на СВОИ команды", "Granted" in own or own.startswith("0") or "QoS" in own, own)
    # Mosquitto 2.x отвечает на SUBACK «Granted», но ACL применяет при ДОСТАВКЕ:
    # проверяем по факту — что реально приходит dev-000.
    sub("tenants/t1/devices/dev-001/commands/req")
    sub("tenants/#")
    bk = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="acl-check-backend")
    bk.username_pw_set("backend", "backend-pass")
    out = subprocess.run(["docker", "port", "miot-mosquitto", "1883/tcp"], capture_output=True, text=True).stdout
    bk.connect("localhost", int(out.split(":")[-1].split()[0]))
    bk.loop_start()
    bk.publish("tenants/t1/devices/dev-001/commands/req", json.dumps({"command_id": "for-dev-001"}),
               qos=1).wait_for_publish(3)
    bk.publish("tenants/t1/devices/dev-000/commands/req", json.dumps({"command_id": "for-dev-000"}),
               qos=1).wait_for_publish(3)
    time.sleep(12)   # за это время симулятор публикует телеметрию dev-001…dev-004
    bk.disconnect()
    bk.loop_stop()
    foreign = [t for t in got if "/dev-000/" not in t]
    check("dev-000 с подпиской tenants/# получает ТОЛЬКО свои топики", not foreign and got,
          f"получено {len(got)}: {sorted(set(got))}")

    # 5. запись в чужой топик: брокер молча отбрасывает (MQTT 3.1.1), видно в журнале
    spy = client("dev-001", "dev-001")
    try_connect(spy)
    spy_got = []
    spy.on_message = lambda cl, u, m: spy_got.append(m.payload)
    spy.subscribe("tenants/t1/devices/dev-001/commands/req", qos=1)
    time.sleep(0.5)
    a.publish("tenants/t1/devices/dev-001/commands/req", json.dumps({"command_id": "evil", "type": "relay"}),
              qos=1).wait_for_publish(3)
    a.publish("tenants/t1/devices/dev-001/telemetry", json.dumps({"metric": "temperature", "value": 99}),
              qos=1).wait_for_publish(3)
    time.sleep(1)
    check("команда от имени dev-000 в топик dev-001 не доставлена", not spy_got, f"dev-001 получил {len(spy_got)}")
    for c in (a, spy):
        c.disconnect()
        c.loop_stop()

    time.sleep(0.5)
    logs = subprocess.run(["docker", "logs", "--since", "60s", "miot-mosquitto"], capture_output=True,
                          text=True)
    lines = [l for l in (logs.stdout + logs.stderr).splitlines()
             if any(k in l for k in ("Denied", "dev-000", "dev-001", "rogue", "no-cert", "plain",
                                     "certificate", "OpenSSL", "Client"))]
    with open("docs/lab11/mqtt-broker.log", "w") as f:
        f.write("\n".join(lines) + "\n")
    denied = [l for l in lines if any(k in l for k in ("Denied", "OpenSSL Error", "certificate"))]
    check("брокер записал отказы в журнал", bool(denied), f"{len(denied)} строк")
    for l in denied[:6]:
        print("    " + l)
    print(f"\n{sum(RESULTS)}/{len(RESULTS)} проверок прошли")
    return 0 if all(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())

"""Сводка батареи (13c) из docs/lab12/battery/{fg,bg_closed,bg_open}.txt + run.log."""
import os
import re

D = os.path.join(os.path.dirname(__file__), "..", "docs", "lab12", "battery")
PHASES = [("fg", "foreground, экран вкл, WS онлайн"), ("bg_closed", "background, WS закрыт (после)"),
          ("bg_open", "background, WS открыт (до)")]


def parse(text):
    r = {}
    m = re.search(r"Total run time: (.+?) realtime", text)
    r["длительность"] = m.group(1) if m else "?"
    sec = re.search(r"^  u0a\d+:\n((?:    .*\n)+)", text, re.M)
    body = sec.group(1) if sec else ""
    m = re.search(r"Total cpu time: u=(\d+)ms s=(\d+)ms", body)
    r["cpu_ms"] = int(m.group(1)) + int(m.group(2)) if m else 0
    m = re.search(r"(Wi-Fi|Mobile) network: ([\d.]+\w+) received, ([\d.]+\w+) sent", body)
    r["сеть"] = f"{m.group(2)} rx / {m.group(3)} tx ({m.group(1)})" if m else "нет данных"
    wl = re.findall(r"Wake lock (\S+).*?: (.+?) partial", body)
    r["wakelock"] = "; ".join(f"{n}: {t}" for n, t in wl) or "—"
    m = re.search(r"Wakeup alarm (.+)", body)
    r["alarms"] = len(re.findall(r"Wakeup alarm", body))
    m = re.search(r"UID u0a\d+: ([\d.]+)", text)
    r["мА·ч (оценка)"] = m.group(1) if m else "?"
    st = re.findall(r"^    (Foreground activities|Top for|Cached for|Background for|Foreground service for): ([^\n(]+)",
                    body, re.M)
    r["состояние процесса"] = "; ".join(f"{a}: {b.strip()}" for a, b in st) or "—"
    return r


log = open(os.path.join(D, "run.log")).read() if os.path.exists(os.path.join(D, "run.log")) else ""
for name, title in PHASES:
    p = os.path.join(D, f"{name}.txt")
    if not os.path.exists(p):
        print(f"{name}: нет дампа")
        continue
    r = parse(open(p).read())
    server = re.search(rf"фаза {name}: сервер — (.+)", log)
    print(f"== {name} — {title}")
    for k, v in r.items():
        print(f"   {k}: {v}")
    if server:
        print(f"   сервер: {server.group(1)}")
    if r["cpu_ms"]:
        m = re.search(r"(\d+)h (\d+)m", r["длительность"]) or re.search(r"()(\d+)m", r["длительность"])
        mins = (int(m.group(1) or 0) * 60 + int(m.group(2))) if m else 0
        if mins:
            print(f"   CPU в среднем: {r['cpu_ms'] / mins / 60 / 10:.3f} % одного ядра ({r['cpu_ms'] / mins:.0f} мс CPU в минуту)")

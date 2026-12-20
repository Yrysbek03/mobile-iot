#!/usr/bin/env python3
"""Генератор синтетического fixture для Lab 2 с ИЗВЕСТНЫМИ дефектами.

  python3 scripts/gen_fixture.py mobile/test/fixtures/telemetry_synthetic.jsonl

Дефекты (как в эталонном fixture курса): 47 дубликатов, 12 битых JSON,
8 NaN, 5 записей из будущего, 3 отрицательные влажности, разрыв 40 минут
у устройства d3 (=> 2 gap: temperature и humidity). Всего 5000 строк.
Интервал между точками ряда — 30 с (CLI: --interval=30).
"""
import json
import random
import sys
from datetime import datetime, timedelta, timezone

random.seed(42)
TOTAL = 5000
DUP, BROKEN, NAN, FUTURE, NEG_HUM = 47, 12, 8, 5, 3
VALID = TOTAL - DUP - BROKEN - NAN - FUTURE - NEG_HUM
BASE = datetime(2026, 10, 1, 0, 0, 0, tzinfo=timezone.utc)
STEP = timedelta(seconds=30)
DEVICES = [f"d{i}" for i in range(1, 9)]
GAP_DEVICE, GAP_FROM_ROUND, GAP_ROUNDS = "d3", 100, 80  # 80 * 30 s = 40 min


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def temp_value(dev, r):
    if dev == "d1" and 200 <= r < 230:
        return round(31.5 + (r - 200) * 0.05, 2)        # пересечение порога 30
    if dev == "d5" and r == 250:
        return 70.0                                       # аномалия
    return round(22 + random.uniform(-0.5, 0.5), 2)


valid = []
r = 0
while len(valid) < VALID:
    ts = BASE + STEP * r
    for dev in DEVICES:
        if dev == GAP_DEVICE and GAP_FROM_ROUND <= r < GAP_FROM_ROUND + GAP_ROUNDS:
            continue
        for metric, unit in (("temperature", "°C"), ("humidity", "%")):
            if len(valid) >= VALID:
                break
            v = temp_value(dev, r) if metric == "temperature" else round(random.uniform(35, 55), 1)
            valid.append(json.dumps({"device_id": dev, "metric": metric, "value": v,
                                     "unit": unit, "ts": iso(ts)}, ensure_ascii=False))
    r += 1
last_ts = BASE + STEP * (r - 1)

lines = list(valid)


def insert_random(line, after_min=50):
    pos = random.randint(after_min, len(lines))
    lines.insert(pos, line)


# дубликаты — вставляем копию сразу после оригинала (в пределах окна дедупа)
for idx in sorted(random.sample(range(100, len(valid) - 10), DUP), reverse=True):
    orig = valid[idx]
    pos = lines.index(orig)
    lines.insert(pos + 1 + random.randint(0, 5), orig)

for i in range(BROKEN):
    s = valid[random.randrange(len(valid))]
    insert_random(s[: random.randint(5, len(s) - 3)])          # обрезанная строка
for i in range(NAN):
    insert_random(f'{{"device_id":"d{1 + i % 8}","metric":"temperature","value":NaN,'
                  f'"unit":"°C","ts":"{iso(BASE + STEP * (10 + i))}"}}')
for i in range(FUTURE):
    insert_random(json.dumps({"device_id": "d2", "metric": "temperature", "value": 21.0,
                              "unit": "°C", "ts": iso(last_ts + timedelta(hours=2 + i))},
                             ensure_ascii=False))
for i in range(NEG_HUM):
    insert_random(json.dumps({"device_id": "d4", "metric": "humidity", "value": -5.0 - i,
                              "unit": "%", "ts": iso(BASE + STEP * (20 + i) + timedelta(seconds=7))},
                             ensure_ascii=False))

assert len(lines) == TOTAL, len(lines)
out = sys.argv[1] if len(sys.argv) > 1 else "telemetry_synthetic.jsonl"
with open(out, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
now = last_ts + timedelta(minutes=1)
print(json.dumps({"lines": TOTAL, "valid": VALID, "duplicates": DUP, "broken_json": BROKEN,
                  "nan": NAN, "future": FUTURE, "negative_humidity": NEG_HUM,
                  "gaps": 2, "now": iso(now)}))

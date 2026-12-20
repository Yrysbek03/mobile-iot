#!/usr/bin/env python3
"""Lab 11, п. 13: «дребезг» датчика у порога 4 часа — сколько уведомлений
без гистерезиса и с ним. Тот же код правил, что в backend (app/rules.py).

Модель датчика: медленный дрейф ±0.6 °C вокруг порога 30 °C (период 50 мин) +
шум σ = 0.25 °C, точка раз в 10 с (1440 точек). Seed фиксирован.
"""
import math
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "backend"))
from app import rules as r  # noqa: E402

HOURS, STEP, LIMIT = 4, 10.0, 30.0


def series(seed: int):
    rnd = random.Random(seed)
    n = int(HOURS * 3600 / STEP)
    return [(i * STEP, LIMIT + 0.6 * math.sin(2 * math.pi * i * STEP / 3000) + rnd.gauss(0, 0.25))
            for i in range(n)]


def count(points, rule: r.ThresholdRule) -> tuple[int, int]:
    st, pushes, incidents = r.ThresholdState(), 0, 0
    for ts, v in points:
        before = st.active
        ev = r.eval_threshold(st, rule, v, ts, "temperature")
        if st.active and not before:
            incidents += 1
        if ev and ev.action == "raise":
            pushes += 1
    return pushes, incidents


VARIANTS = [
    ("простой порог (каждое пересечение)", r.ThresholdRule(high=LIMIT, hysteresis=0, delay_on=0, cooldown=0)),
    ("+ гистерезис 0.5 °C", r.ThresholdRule(high=LIMIT, hysteresis=0.5, delay_on=0, cooldown=0)),
    ("+ delay_on 30 с", r.ThresholdRule(high=LIMIT, hysteresis=0.5, delay_on=30, cooldown=0)),
    ("+ cooldown 10 мин (как в backend)", r.ThresholdRule(high=LIMIT, hysteresis=0.5, delay_on=30, cooldown=600)),
]

if __name__ == "__main__":
    seeds = range(1, 11)
    print(f"{HOURS} ч, точка раз в {STEP:g} с, порог {LIMIT} °C, дрейф ±0.6 °C, шум σ=0.25 °C; "
          f"среднее по {len(seeds)} прогонам (seed 1..10)\n")
    print(f"{'вариант':42} {'push':>8} {'в час':>7}  min–max")
    for name, rule in VARIANTS:
        vals = [count(series(s), rule)[0] for s in seeds]
        avg = sum(vals) / len(vals)
        print(f"{name:42} {avg:8.1f} {avg / HOURS:7.1f}  {min(vals)}–{max(vals)}")
    above = sum(1 for _, v in series(1) if v > LIMIT) / (HOURS * 3600 / STEP)
    print(f"\nдоля точек выше порога (seed 1): {above:.0%} — датчик реально «живёт» на пороге")

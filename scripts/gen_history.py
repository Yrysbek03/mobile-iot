#!/usr/bin/env python3
"""Lab 9: история телеметрии для экрана аналитики (>= 7 дней, 4 метрики).

Пишет прямо в PostgreSQL стенда через `docker compose exec postgres psql`
(COPY во временную таблицу + INSERT ... ON CONFLICT DO NOTHING — повторный
запуск и пересечение с данными симулятора безопасны), затем обновляет
continuous aggregates.

В данные специально заложено то, что должен показать график:
  * разрывы связи (устройство молчит от 20 минут до 3 часов);
  * короткие пики (30 с, +60 % к уровню) — среднее по бакету их прячет,
    полоса min–max показывает.

  python3 scripts/gen_history.py --device dev-000 --days 30
  python3 scripts/gen_history.py --device dev-000 --days 365 --coarse-after 30
  python3 scripts/gen_history.py --device dev-000 --days 1 --dry-run   # только посчитать
"""
import argparse
import math
import os
import random
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone

UTC = timezone.utc

# имя, единица, база, суточная амплитуда, sigma шума, min, max  (профиль env симулятора)
METRICS = [
    ("temperature", "C", 22.0, 4.0, 0.15, -40, 85),
    ("humidity", "%", 55.0, 12.0, 0.50, 0, 100),
    ("pressure", "hPa", 1013.0, 3.0, 0.20, 800, 1100),
    ("light", "lux", 400.0, 400.0, 20.0, 0, 100000),
]


def psql(args: list[str], stdin=None, capture=False):
    env = [l.strip().split("=", 1) for l in open(".env") if "=" in l and not l.startswith("#")] \
        if os.path.exists(".env") else []
    cfg = dict(env)
    cmd = ["docker", "compose", "exec", "-T", "postgres", "psql", "-v", "ON_ERROR_STOP=1",
           "-U", cfg.get("POSTGRES_USER", "miot"), "-d", cfg.get("POSTGRES_DB", "miot"), *args]
    return subprocess.run(cmd, stdin=stdin, capture_output=capture, text=capture, check=True)


def gaps_for(start: datetime, end: datetime, rnd: random.Random) -> list[tuple[float, float]]:
    """2–3 разрыва в неделю, от 20 минут до 3 часов."""
    out, t = [], start.timestamp()
    while t < end.timestamp():
        t += rnd.uniform(1.5, 4.0) * 86400
        out.append((t, t + rnd.uniform(20 * 60, 3 * 3600)))
    return out


def rows(device_id: str, start: datetime, end: datetime, interval: float,
         coarse_before: datetime | None, coarse_interval: float, seed: int):
    rnd = random.Random(seed)
    gaps = gaps_for(start, end, rnd)
    noise = [0.0] * len(METRICS)
    t = start.timestamp()
    gi = 0
    while t < end.timestamp():
        step = coarse_interval if coarse_before and t < coarse_before.timestamp() else interval
        while gi < len(gaps) and t > gaps[gi][1]:
            gi += 1
        if gi < len(gaps) and gaps[gi][0] <= t <= gaps[gi][1]:
            t += step
            continue
        ts = datetime.fromtimestamp(t, UTC).strftime("%Y-%m-%d %H:%M:%S+00")
        day_sec = t % 86400
        spike = 14 * 3600 <= day_sec < 14 * 3600 + 30 and int(t // 86400) % 2 == 0
        for i, (name, unit, base, amp, sigma, lo, hi) in enumerate(METRICS):
            noise[i] = 0.85 * noise[i] + rnd.gauss(0.0, sigma)      # инерционный шум AR(1)
            v = base + amp * math.sin(2 * math.pi * t / 86400) + noise[i]
            if spike and name == "temperature":
                v += base * 0.6
            v = max(lo, min(hi, v))
            yield f"{device_id},{name},{ts},{v:.2f},{unit}\n"
        t += step


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--device", default="dev-000", help="device_key или UUID")
    ap.add_argument("--days", type=float, default=30)
    ap.add_argument("--interval", type=float, default=10, help="шаг свежих данных, с")
    ap.add_argument("--coarse-after", type=float, default=0,
                    help="данные старше N дней писать реже (0 — весь период с --interval)")
    ap.add_argument("--coarse-interval", type=float, default=60)
    ap.add_argument("--seed", type=int, default=9)
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    end = datetime.now(UTC).replace(microsecond=0)
    end -= timedelta(seconds=end.timestamp() % a.interval)
    start = end - timedelta(days=a.days)
    coarse_before = end - timedelta(days=a.coarse_after) if a.coarse_after else None

    if a.dry_run:
        n = sum(1 for _ in rows("x", start, end, a.interval, coarse_before, a.coarse_interval, a.seed))
        print(f"{n} строк за {a.days:g} дн. ({n // len(METRICS)} моментов × {len(METRICS)} метрики)")
        return

    out = psql(["-At", "-c",
                f"SELECT id FROM devices WHERE device_key = '{a.device}' OR id::text = '{a.device}' LIMIT 1"],
               capture=True).stdout.strip()
    if not out:
        sys.exit(f"устройство {a.device} не найдено (оно появляется после первого сообщения симулятора)")
    device_id = out

    print(f"устройство {a.device} ({device_id}): {start:%Y-%m-%d %H:%M} … {end:%Y-%m-%d %H:%M} UTC")
    t0 = time.time()
    proc = subprocess.Popen(
        ["docker", "compose", "exec", "-T", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-q",
         "-U", os.environ.get("POSTGRES_USER", "miot"), "-d", os.environ.get("POSTGRES_DB", "miot")],
        stdin=subprocess.PIPE, text=True)
    w = proc.stdin
    w.write("CREATE TEMP TABLE _hist (device_id uuid, metric text, ts timestamptz, value float8, unit text);\n")
    w.write("\\copy _hist FROM STDIN WITH (FORMAT csv)\n")
    n = 0
    for line in rows(device_id, start, end, a.interval, coarse_before, a.coarse_interval, a.seed):
        w.write(line)
        n += 1
    w.write("\\.\n")
    w.write("INSERT INTO telemetry (device_id, metric, ts, value, unit) "
            "SELECT device_id, metric, ts, value, unit FROM _hist ON CONFLICT DO NOTHING;\n")
    w.close()
    if proc.wait() != 0:
        sys.exit("psql завершился с ошибкой")
    print(f"вставлено до {n} строк за {time.time() - t0:.1f} с; обновляю агрегаты…")

    for view in ("telemetry_1m", "telemetry_15m", "telemetry_1h", "telemetry_1d"):
        t1 = time.time()
        psql(["-q", "-c", f"CALL refresh_continuous_aggregate('{view}', "
                          f"'{start:%Y-%m-%d %H:%M:%S}+00', '{end:%Y-%m-%d %H:%M:%S}+00')"])
        print(f"  {view}: {time.time() - t1:.1f} с")
    print("готово")


if __name__ == "__main__":
    os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    main()

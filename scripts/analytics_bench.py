#!/usr/bin/env python3
"""Lab 9, измерения 14a/14b/14d: время ответа и размер JSON ряда для графика.

Для каждого периода — N запросов к GET /devices/{id}/telemetry/series:
медиана wall-clock, время SQL (db_ms из ответа), размер ответа, число точек,
выбранный бакет и источник. Плюс сравнения:
  * материализованный агрегат (mode=cagg) против GROUP BY на лету (mode=live);
  * raw за 6 ч против агрегата 1m за те же 6 ч;
  * Execution Time из EXPLAIN ANALYZE (explain=true, только admin).

  python3 scripts/analytics_bench.py --device dev-000 [--metric temperature] [-n 10]
"""
import argparse
import gzip
import json
import re
import statistics
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

UTC = timezone.utc


def call(url, token=None, body=None):
    req = urllib.request.Request(url, data=json.dumps(body).encode() if body else None)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if body:
        req.add_header("Content-Type", "application/json")
    t0 = time.perf_counter()
    with urllib.request.urlopen(req, timeout=120) as r:
        raw = r.read()
    return raw, (time.perf_counter() - t0) * 1000


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--api", default="http://localhost:8000")
    ap.add_argument("--email", default="demo@miot.local")
    ap.add_argument("--password", default="demo12345")
    ap.add_argument("--device", default="dev-000")
    ap.add_argument("--metric", default="temperature")
    ap.add_argument("-n", type=int, default=10)
    a = ap.parse_args()

    raw, _ = call(f"{a.api}/api/v1/auth/login", body={"email": a.email, "password": a.password})
    token = json.loads(raw)["access_token"]
    now = datetime.now(UTC).replace(microsecond=0)

    def measure(label, delta, **extra):
        q = {"metric": a.metric, "from": (now - delta).isoformat(), "to": now.isoformat(), **extra}
        url = f"{a.api}/api/v1/devices/{a.device}/telemetry/series?" + urllib.parse.urlencode(q)
        try:
            call(url, token)                                  # прогрев
            times, body = [], b""
            for _ in range(a.n):
                body, ms = call(url, token)
                times.append(ms)
        except urllib.error.HTTPError as e:
            print(f"{label:<26} HTTP {e.code}: {e.read().decode()[:160]}")
            return
        j = json.loads(body)
        plan_ms = ""
        try:
            pj = json.loads(call(url + "&explain=true", token)[0])
            m = re.search(r"Execution Time: ([\d.]+) ms", "\n".join(pj.get("plan") or []))
            plan_ms = m.group(1) if m else ""
        except urllib.error.HTTPError:
            pass
        print(f"{label:<26} {j['bucket']:>4} {j['source']:<26} "
              f"{j['rows_read']:>7} {len(j['points']):>6} "
              f"{statistics.median(times):>8.1f} {max(times):>8.1f} {j['db_ms']:>8.2f} {plan_ms:>9} "
              f"{len(body) / 1024:>8.1f} {len(gzip.compress(body)) / 1024:>8.1f} "
              f"{j['stats']['missing_ratio'] * 100:>6.1f}")

    print(f"# {now.isoformat()}  device={a.device} metric={a.metric}  n={a.n} запросов на строку")
    print(f"{'запрос':<26} {'bkt':>4} {'источник':<26} {'строк':>7} {'точек':>6} "
          f"{'p50,мс':>8} {'max,мс':>8} {'SQL,мс':>8} {'EXPLAIN':>9} {'КБ':>8} {'gzip,КБ':>8} {'проп,%':>6}")
    print("## 14a/14b: bucket=auto")
    for label, d in [("1 ч", timedelta(hours=1)), ("24 ч", timedelta(hours=24)),
                     ("30 д", timedelta(days=30)), ("1 год", timedelta(days=365))]:
        measure(label, d)
    print("## агрегат (cagg) против GROUP BY по сырым (live)")
    for label, d, b in [("24 ч 15m cagg", timedelta(hours=24), "15m"),
                        ("30 д 1h cagg", timedelta(days=30), "1h"),
                        ("1 год 1d cagg", timedelta(days=365), "1d")]:
        measure(label, d, bucket=b, mode="cagg")
        measure(label.replace("cagg", "live"), d, bucket=b, mode="live")
    print("## 14d: raw за 6 ч против агрегата 1m")
    measure("6 ч raw (max_points=1000)", timedelta(hours=6), bucket="raw", max_points=1000)
    measure("6 ч 1m", timedelta(hours=6), bucket="1m")
    print("## защита: raw за 24 ч")
    measure("24 ч raw", timedelta(hours=24), bucket="raw")


if __name__ == "__main__":
    main()

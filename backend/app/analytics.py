"""Lab 9: агрегация временных рядов для графика — чистые функции без БД.

Правило экрана: в ответе не больше ~1000 точек, какой бы период ни запросили.
Достигается двумя ступенями:
  1. выбор источника по диапазону (raw или материализованный агрегат);
  2. прореживание до max_points: LTTB для raw, слияние бакетов для агрегатов.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import NamedTuple


@dataclass(frozen=True)
class Bucket:
    name: str          # значение параметра ?bucket= и поле ответа
    seconds: int       # 0 — сырые данные
    source: str        # таблица / continuous aggregate

    @property
    def is_raw(self) -> bool:
        return self.seconds == 0


RAW = Bucket("raw", 0, "telemetry")
BUCKETS: tuple[Bucket, ...] = (
    RAW,
    Bucket("1m", 60, "telemetry_1m"),
    Bucket("15m", 900, "telemetry_15m"),
    Bucket("1h", 3600, "telemetry_1h"),
    Bucket("1d", 86400, "telemetry_1d"),
)
BY_NAME = {b.name: b for b in BUCKETS}

DEFAULT_MAX_POINTS = 800
HARD_MAX_POINTS = 1000
RAW_AUTO_MAX_RANGE = 3600        # auto отдаёт raw только до 1 часа
RAW_MAX_RANGE = 6 * 3600         # явный bucket=raw — не более 6 часов (иначе 422)
RAW_ROW_CAP = 50_000             # предохранитель: 6 ч при 1 Гц = 21 600 строк


def choose_bucket(range_sec: float, max_points: int = DEFAULT_MAX_POINTS) -> Bucket:
    """bucket=auto: самый мелкий источник, который укладывается в max_points.

    1 ч -> raw, 6 ч -> 1m (360), 24 ч -> 15m (96), 7 д -> 15m (672),
    30 д -> 1h (720), 1 год -> 1d (365). Свыше ~2 лет точек 1d становится
    больше лимита — тогда остаётся 1d, а ответ дополнительно сливается
    функцией merge_buckets.
    """
    if range_sec <= RAW_AUTO_MAX_RANGE:
        return RAW
    for b in BUCKETS[1:]:
        if range_sec / b.seconds <= max_points:
            return b
    return BUCKETS[-1]


def suggest_bucket(range_sec: float) -> str:
    return choose_bucket(max(range_sec, RAW_AUTO_MAX_RANGE + 1)).name


class Agg(NamedTuple):
    """Один бакет: начало (unix-секунды), min, max, avg, число измерений."""
    ts: float
    min: float
    max: float
    avg: float
    n: int


def lttb(points: list[tuple[float, float]], threshold: int) -> list[tuple[float, float]]:
    """Largest-Triangle-Three-Buckets: прореживание с сохранением формы ряда.

    В отличие от «каждой N-й точки» не теряет пики: из каждого бакета берётся
    точка, образующая наибольший треугольник с уже выбранной и со средним
    следующего бакета. Первая и последняя точки сохраняются всегда.
    points: [(unix_ts, value)], отсортированы по времени.
    """
    n = len(points)
    if threshold >= n or threshold <= 2:
        return list(points)
    every = (n - 2) / (threshold - 2)
    sampled = [points[0]]
    a = 0
    for i in range(threshold - 2):
        start = int((i + 1) * every) + 1
        end = min(int((i + 2) * every) + 1, n)
        span = max(end - start, 1)
        avg_x = sum(p[0] for p in points[start:end]) / span
        avg_y = sum(p[1] for p in points[start:end]) / span
        rs = int(i * every) + 1
        re = min(int((i + 1) * every) + 1, n)
        ax, ay = points[a]
        best_area, best_idx = -1.0, rs
        for j in range(rs, re):
            area = abs((ax - avg_x) * (points[j][1] - ay)
                       - (ax - points[j][0]) * (avg_y - ay)) * 0.5
            if area > best_area:
                best_area, best_idx = area, j
        sampled.append(points[best_idx])
        a = best_idx
    sampled.append(points[-1])
    return sampled


def merge_buckets(rows: list[Agg], max_points: int) -> list[Agg]:
    """Слияние соседних бакетов агрегата до max_points без потери экстремумов:
    min = min(min), max = max(max), avg — взвешенное по числу измерений.
    Бакеты через разрыв данных не объединяются, чтобы «дыра» осталась видна.
    """
    if len(rows) <= max_points or max_points < 1:
        return list(rows)
    k = -(-len(rows) // max_points)          # ceil
    step = _median_step(rows)
    out: list[Agg] = []
    group: list[Agg] = []
    for r in rows:
        if group and (len(group) >= k or (step and r.ts - group[-1].ts > 3 * step)):
            out.append(_fold(group))
            group = []
        group.append(r)
    if group:
        out.append(_fold(group))
    if len(out) > max_points:                # много разрывов — редкий случай
        return merge_buckets(out, max_points)
    return out


def _median_step(rows: list[Agg]) -> float:
    deltas = sorted(b.ts - a.ts for a, b in zip(rows, rows[1:]))
    return deltas[len(deltas) // 2] if deltas else 0.0


def _fold(group: list[Agg]) -> Agg:
    n = sum(g.n for g in group)
    avg = sum(g.avg * g.n for g in group) / n if n else group[0].avg
    return Agg(group[0].ts, min(g.min for g in group), max(g.max for g in group), avg, n)


def percentile(sorted_values: list[float], q: float) -> float | None:
    """Линейная интерполяция, как percentile_cont в PostgreSQL."""
    if not sorted_values:
        return None
    if len(sorted_values) == 1:
        return sorted_values[0]
    pos = q * (len(sorted_values) - 1)
    lo = int(pos)
    hi = min(lo + 1, len(sorted_values) - 1)
    return sorted_values[lo] + (sorted_values[hi] - sorted_values[lo]) * (pos - lo)


def weighted_percentile(pairs: list[tuple[float, int]], q: float) -> float | None:
    """Перцентиль по бакетам (значение, вес=число измерений) — приближение,
    когда сырых данных за период слишком много, чтобы сортировать их все."""
    pairs = sorted(p for p in pairs if p[1] > 0)
    total = sum(w for _, w in pairs)
    if not total:
        return None
    target = q * total
    acc = 0
    for v, w in pairs:
        acc += w
        if acc >= target:
            return v
    return pairs[-1][0]


def summarize(rows: list[Agg], *, range_sec: float, interval_sec: float,
              p95: float | None, p95_basis: str) -> dict:
    """Статистика за период по ВСЕМ прочитанным бакетам (до прореживания).

    missing_ratio = 1 - actual/expected отличает «значение не менялось»
    (точки есть, линия ровная) от «данных не было» (точек нет).
    """
    count = sum(r.n for r in rows)
    expected = max(int(range_sec // interval_sec), 1) if interval_sec > 0 else count
    if not rows:
        return {"min": None, "max": None, "avg": None, "p95": None, "p95_basis": p95_basis,
                "count": 0, "expected": expected, "missing_ratio": 1.0}
    return {
        "min": min(r.min for r in rows),
        "max": max(r.max for r in rows),
        "avg": sum(r.avg * r.n for r in rows) / count if count else None,
        "p95": p95,
        "p95_basis": p95_basis,
        "count": count,
        "expected": expected,
        "missing_ratio": round(min(max(1 - count / expected, 0.0), 1.0), 4),
    }

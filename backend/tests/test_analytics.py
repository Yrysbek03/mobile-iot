"""Lab 9: выбор бакета, LTTB, слияние бакетов, статистика (без БД)."""
import math

import pytest

from app import analytics as an

H, D = 3600, 86400


@pytest.mark.parametrize("range_sec, expected, points", [
    (30 * 60, "raw", None),            # 30 мин — сырые
    (1 * H, "raw", None),              # ровно час — ещё сырые
    (1 * H + 1, "1m", 61),             # чуть больше часа — уже агрегат
    (6 * H, "1m", 360),                # 6 ч = 360 точек, а не 21 600 сырых
    (24 * H, "15m", 96),               # 1m дал бы 1440 > 800
    (7 * D, "15m", 672),
    (30 * D, "1h", 720),               # 15m дал бы 2880
    (365 * D, "1d", 365),              # 1h дал бы 8760
])
def test_choose_bucket(range_sec, expected, points):
    b = an.choose_bucket(range_sec, max_points=800)
    assert b.name == expected
    if points is not None:
        assert math.ceil(range_sec / b.seconds) == points <= 800


def test_choose_bucket_respects_smaller_limit():
    # тот же диапазон при max_points=100 требует более крупного бакета
    assert an.choose_bucket(6 * H, max_points=800).name == "1m"
    assert an.choose_bucket(6 * H, max_points=100).name == "15m"


def test_choose_bucket_beyond_all_aggregates_falls_back_to_1d():
    assert an.choose_bucket(10 * 365 * D, max_points=800).name == "1d"


def _series(n):
    return [(float(i), math.sin(i / 20.0)) for i in range(n)]


def test_lttb_keeps_first_last_and_count():
    pts = _series(5000)
    out = an.lttb(pts, 800)
    assert len(out) == 800
    assert out[0] == pts[0] and out[-1] == pts[-1]
    assert [p[0] for p in out] == sorted(p[0] for p in out)      # порядок по времени
    assert set(out) <= set(pts)                                  # только реальные точки


def test_lttb_keeps_spike_that_every_nth_would_drop():
    pts = [(float(i), 22.0) for i in range(3000)]
    pts[1777] = (1777.0, 90.0)                                   # авария на 1 точку
    assert all(p[1] == 22.0 for p in pts[::4])                   # «каждая 4-я» её теряет
    assert max(p[1] for p in an.lttb(pts, 750)) == 90.0


def test_lttb_noop_when_small_or_degenerate():
    pts = _series(10)
    assert an.lttb(pts, 800) == pts
    assert an.lttb(pts, 2) == pts
    assert an.lttb([], 800) == []


def test_merge_buckets_preserves_extremes_and_weighted_avg():
    rows = [an.Agg(i * 60.0, 20.0, 21.0, 20.5, 6) for i in range(1000)]
    rows[500] = an.Agg(500 * 60.0, 20.0, 90.0, 30.0, 6)          # пик внутри бакета
    out = an.merge_buckets(rows, 100)
    assert len(out) <= 100
    assert max(r.max for r in out) == 90.0
    assert sum(r.n for r in out) == 6000
    total = sum(r.avg * r.n for r in out) / 6000
    assert total == pytest.approx(sum(r.avg * r.n for r in rows) / 6000)


def test_merge_buckets_does_not_bridge_gaps():
    left = [an.Agg(i * 60.0, 1, 1, 1, 1) for i in range(300)]
    right = [an.Agg(100_000 + i * 60.0, 2, 2, 2, 1) for i in range(300)]
    out = an.merge_buckets(left + right, 60)
    # ни один объединённый бакет не содержит данные с обеих сторон разрыва
    assert all(r.min == r.max for r in out)


def test_percentiles():
    assert an.percentile([float(i) for i in range(1, 101)], 0.95) == pytest.approx(95.05)
    assert an.percentile([], 0.95) is None
    assert an.percentile([7.0], 0.95) == 7.0
    assert an.weighted_percentile([(10.0, 95), (99.0, 5)], 0.95) == 10.0
    assert an.weighted_percentile([(10.0, 94), (99.0, 6)], 0.95) == 99.0
    assert an.weighted_percentile([], 0.95) is None


def test_summarize_missing_ratio_and_avg_hides_spike():
    # час при интервале 10 с = 360 ожидаемых измерений; пришло 270 -> 25 % пропусков
    rows = [an.Agg(i * 60.0, 22.0, 22.4, 22.2, 6) for i in range(45)]
    rows[10] = an.Agg(600.0, 22.0, 90.0, 33.5, 6)                # пик 90 °C на одну точку
    s = an.summarize(rows, range_sec=3600, interval_sec=10, p95=22.4, p95_basis="raw")
    assert s["count"] == 270 and s["expected"] == 360
    assert s["missing_ratio"] == 0.25
    assert s["max"] == 90.0                                      # максимум аварию видит
    assert s["avg"] < 23.0                                       # а среднее её прячет


def test_summarize_empty_period_is_fully_missing():
    s = an.summarize([], range_sec=3600, interval_sec=10, p95=None, p95_basis="raw")
    assert s["count"] == 0 and s["missing_ratio"] == 1.0 and s["avg"] is None

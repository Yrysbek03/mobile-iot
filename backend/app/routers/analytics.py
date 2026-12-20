"""Lab 9: ряд для графика — агрегаты, auto-bucket, прореживание, статистика.

GET /api/v1/devices/{id}/telemetry/series?metric=&from=&to=&bucket=auto&max_points=800

Отдельный путь, а не параметр существующего /telemetry: у ответа другая
форма (min/max/avg/n вместо сырых точек), и клиенты Lab 4–7 не ломаются.
"""
import time
from datetime import datetime, timedelta, timezone
from typing import Annotated, Literal

from fastapi import APIRouter, HTTPException, Query, Response
from sqlalchemy import text

from app import analytics as an
from app.deps import CurrentUser, DeviceDep, SessionDep
from app.schemas import SeriesOut

router = APIRouter(prefix="/api/v1/devices", tags=["analytics"])
UTC = timezone.utc

# Сырые данные для точного p95 читаем только на коротких периодах.
P95_RAW_MAX_RANGE = 24 * 3600

_RAW_SQL = text("""
    SELECT extract(epoch FROM ts) AS t, value
    FROM telemetry
    WHERE device_id = :device AND metric = :metric AND ts >= :start AND ts < :end
    ORDER BY ts
    LIMIT :cap
""")

# date_bin работает и в обычном PostgreSQL 14+, поэтому этот же запрос —
# «агрегация на лету» для сравнения с материализованными агрегатами.
_LIVE_SQL = text("""
    SELECT extract(epoch FROM date_bin(CAST(:width AS interval), ts, TIMESTAMPTZ '2000-01-01')) AS t,
           min(value) AS mn, max(value) AS mx, avg(value) AS av, count(*) AS n
    FROM telemetry
    WHERE device_id = :device AND metric = :metric AND ts >= :start AND ts < :end
    GROUP BY 1
    ORDER BY 1
""")

_P95_SQL = text("""
    SELECT percentile_cont(0.95) WITHIN GROUP (ORDER BY value)
    FROM telemetry
    WHERE device_id = :device AND metric = :metric AND ts >= :start AND ts < :end
""")

_UNIT_SQL = text("""
    SELECT unit FROM telemetry
    WHERE device_id = :device AND metric = :metric AND ts < :end
    ORDER BY ts DESC LIMIT 1
""")


def _cagg_sql(view: str):
    # имя берётся только из белого списка analytics.BUCKETS — не из запроса
    return text(f"""
        SELECT extract(epoch FROM bucket) AS t, min_value AS mn, max_value AS mx,
               avg_value AS av, n
        FROM {view}
        WHERE device_id = :device AND metric = :metric AND bucket >= :start AND bucket < :end
        ORDER BY bucket
    """)


def _aware(dt: datetime) -> datetime:
    return dt if dt.tzinfo else dt.replace(tzinfo=UTC)


def _interval_sec(device) -> float:
    for cfg in (device.config_reported, device.config_desired):
        v = (cfg or {}).get("telemetry_interval")
        if isinstance(v, (int, float)) and v > 0:
            return float(v)
    return 10.0


@router.get("/{device_id}/telemetry/series", response_model=SeriesOut,
            summary="Ряд для графика: min/max/avg по бакетам, не более 1000 точек")
async def get_series(
    device: DeviceDep,
    session: SessionDep,
    user: CurrentUser,
    response: Response,
    metric: Annotated[str, Query(min_length=1, max_length=64)],
    from_: Annotated[datetime, Query(alias="from")],
    to: Annotated[datetime | None, Query()] = None,
    bucket: Annotated[Literal["auto", "raw", "1m", "15m", "1h", "1d"], Query()] = "auto",
    max_points: Annotated[int, Query(ge=10, le=an.HARD_MAX_POINTS)] = an.DEFAULT_MAX_POINTS,
    mode: Annotated[Literal["cagg", "live"], Query(
        description="cagg — материализованные агрегаты; live — GROUP BY по сырым (для сравнения)",
    )] = "cagg",
    explain: Annotated[bool, Query(description="вернуть EXPLAIN ANALYZE (только admin)")] = False,
) -> dict:
    now = datetime.now(UTC)
    start = _aware(from_)
    end = min(_aware(to) if to else now, now + timedelta(minutes=1))
    if start >= end:
        raise HTTPException(status_code=422, detail="'from' must be earlier than 'to'")
    range_sec = (end - start).total_seconds()

    chosen = an.choose_bucket(range_sec, max_points) if bucket == "auto" else an.BY_NAME[bucket]
    if chosen.is_raw and range_sec > an.RAW_MAX_RANGE:
        raise HTTPException(status_code=422, detail={
            "code": "raw_range_too_large",
            "message": "Сырые данные отдаются не более чем за 6 часов. "
                       "Используйте bucket=auto или агрегат.",
            "max_range_sec": an.RAW_MAX_RANGE,
            "suggested_bucket": an.suggest_bucket(range_sec),
        })

    params = {"device": device.id, "metric": metric, "start": start, "end": end}
    if chosen.is_raw:
        stmt, source = _RAW_SQL, chosen.source
        params["cap"] = an.RAW_ROW_CAP
    elif mode == "live":
        stmt, source = _LIVE_SQL, "telemetry (live GROUP BY)"
        params["width"] = timedelta(seconds=chosen.seconds)
    else:
        # бакет, в который попадает from, тоже нужен — выравниваем начало вниз
        aligned = start.timestamp() // chosen.seconds * chosen.seconds
        params["start"] = datetime.fromtimestamp(aligned, UTC)
        stmt, source = _cagg_sql(chosen.source), chosen.source

    plan: list[str] | None = None
    if explain:
        if user.role != "admin":
            raise HTTPException(status_code=403, detail="explain is admin-only")
        compiled = str(stmt)
        rows_plan = await session.execute(text("EXPLAIN (ANALYZE, BUFFERS) " + compiled), params)
        plan = [r[0] for r in rows_plan]

    t0 = time.perf_counter()
    db_rows = (await session.execute(stmt, params)).all()
    db_ms = (time.perf_counter() - t0) * 1000

    if chosen.is_raw:
        rows = [an.Agg(float(t), float(v), float(v), float(v), 1) for t, v in db_rows]
    else:
        rows = [an.Agg(float(t), float(mn), float(mx), float(av), int(n))
                for t, mn, mx, av, n in db_rows]

    # --- статистика считается по всем прочитанным данным, до прореживания
    if chosen.is_raw:
        p95, basis = an.percentile(sorted(r.avg for r in rows), 0.95), "raw"
    elif range_sec <= P95_RAW_MAX_RANGE:
        p95 = (await session.execute(_P95_SQL, {
            "device": device.id, "metric": metric, "start": start, "end": end,
        })).scalar()
        basis = "raw"
    else:
        p95, basis = an.weighted_percentile([(r.avg, r.n) for r in rows], 0.95), "bucket_avg"
    interval = _interval_sec(device)
    stats = an.summarize(rows, range_sec=range_sec, interval_sec=interval,
                         p95=p95, p95_basis=basis)

    # --- прореживание до max_points
    read = len(rows)
    if chosen.is_raw and read > max_points:
        keep = an.lttb([(r.ts, r.avg) for r in rows], max_points)
        rows = [an.Agg(t, v, v, v, 1) for t, v in keep]
    elif read > max_points:
        rows = an.merge_buckets(rows, max_points)

    unit = (await session.execute(_UNIT_SQL, {
        "device": device.id, "metric": metric, "end": end,
    })).scalar()

    response.headers["Server-Timing"] = f"db;dur={db_ms:.1f}"
    response.headers["Cache-Control"] = "private, max-age=30"
    return {
        "device_id": device.device_key,
        "metric": metric,
        "unit": unit,
        "from": start,
        "to": end,
        "requested_bucket": bucket,
        "bucket": chosen.name,
        "bucket_sec": chosen.seconds,
        "source": source,
        "interval_sec": interval,
        "max_points": max_points,
        "rows_read": read,
        "downsampled": len(rows) < read,
        "db_ms": round(db_ms, 2),
        # компактная форма: массивы вместо объектов, время — unix-мс (UTC):
        # строка точки ~37 символов против ~78 у объекта с ISO-временем.
        "columns": ["ts_ms", "min", "max", "avg", "n"],
        "points": [
            [int(r.ts * 1000), round(r.min, 3), round(r.max, 3), round(r.avg, 3), r.n]
            for r in rows
        ],
        "stats": stats,
        "plan": plan,
    }

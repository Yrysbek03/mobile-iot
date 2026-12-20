"""Liveness и readiness. /healthz не ходит в зависимости — иначе это не liveness."""
from fastapi import APIRouter, Response, status
from sqlalchemy import text

from app import cache
from app.db import engine
from app.mqtt import bridge

router = APIRouter(tags=["health"])


@router.get("/healthz", summary="Liveness probe")
async def healthz() -> dict:
    return {"status": "ok"}


@router.get("/readyz", summary="Readiness probe")
async def readyz(response: Response) -> dict:
    checks = {"mqtt": bridge.connected, "redis": await cache.ping()}
    try:
        async with engine.connect() as conn:
            await conn.execute(text("SELECT 1"))
        checks["postgres"] = True
    except Exception:  # noqa: BLE001
        checks["postgres"] = False

    if not all(checks.values()):
        response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
    return {"status": "ready" if all(checks.values()) else "degraded", "checks": checks}

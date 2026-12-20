"""Redis: снимок последнего состояния устройства для «холодного старта» дашборда."""
import json
from typing import Any

import redis.asyncio as aioredis

from app.config import settings

_redis: aioredis.Redis | None = None


def get_redis() -> aioredis.Redis:
    global _redis
    if _redis is None:
        _redis = aioredis.from_url(settings.redis_url, decode_responses=True)
    return _redis


async def close_redis() -> None:
    global _redis
    if _redis is not None:
        await _redis.aclose()
        _redis = None


def _key(device_id: str) -> str:
    return f"device:{device_id}:state"


async def set_state(device_id: str, state: dict[str, Any], ttl: int = 3600) -> None:
    try:
        await get_redis().set(_key(device_id), json.dumps(state, default=str), ex=ttl)
    except Exception:  # noqa: BLE001 — кэш не должен ронять ingest
        pass


async def get_state(device_id: str) -> dict[str, Any] | None:
    try:
        raw = await get_redis().get(_key(device_id))
        return json.loads(raw) if raw else None
    except Exception:  # noqa: BLE001
        return None


async def ping() -> bool:
    try:
        return bool(await get_redis().ping())
    except Exception:  # noqa: BLE001
        return False

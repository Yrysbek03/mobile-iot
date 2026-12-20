"""Lab 7 — WebSocket-хаб телеметрии с подпиской по видимости.

Протокол (клиент -> сервер):
    {"op": "auth", "token": "<access JWT>"}            первым сообщением (<= 5 с)
    {"op": "subscribe",   "device_ids": ["d1", ...]}  только СВОИ устройства, лимит 50
    {"op": "unsubscribe", "device_ids": [...]}
    {"op": "pong"}
Сервер -> клиент:
    {"type": "telemetry", device_id, metric, value, unit, ts, server_ts}
    {"type": "status", device_id, status, ts, server_ts}
    {"type": "subscribed", "device_ids": [...], "rejected": [...]}
    {"type": "ping", "server_ts": ...}                 каждые 20 с
    {"type": "error", "code": ..., "message": ...}

Fan-out между инстансами backend — через Redis pub/sub: ingest публикует
в канал telemetry:{device_id}, КАЖДЫЙ инстанс подписан на telemetry:* и
доставляет сообщение своим локальным WS-клиентам. Поэтому клиент,
подключённый к инстансу B, получит точку, принятую инстансом A.

Подключение (main.py):
    from app.realtime.ws_hub import router as ws_router, start_fanout, stop_fanout
    app.include_router(ws_router)
    @app.on_event("startup")  async def _s(): await start_fanout(os.environ["REDIS_URL"])
    @app.on_event("shutdown") async def _d(): await stop_fanout()
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
from collections import defaultdict
from datetime import datetime, timezone
from typing import Awaitable, Callable, Iterable, Optional

from fastapi import APIRouter, WebSocket, WebSocketDisconnect

log = logging.getLogger("ws_hub")
router = APIRouter()

PING_INTERVAL_S = float(os.getenv("WS_PING_INTERVAL", "20"))
AUTH_TIMEOUT_S = 5.0
MAX_SUBSCRIPTIONS = 50
CLOSE_UNAUTHORIZED = 4401


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


# --------------------------------------------------------------------------- deps
# Эти две функции нужно связать с вашим backend (см. INTEGRATION.md).

TokenDecoder = Callable[[str], Awaitable[Optional[str]]]          # token -> user_id
DeviceLookup = Callable[[str], Awaitable[set[str]]]               # user_id -> device ids


async def default_decode_token(token: str) -> Optional[str]:
    import jwt  # PyJWT

    try:
        payload = jwt.decode(
            token,
            os.environ.get("JWT_SECRET", "change-me"),
            algorithms=[os.environ.get("JWT_ALGORITHM", "HS256")],
        )
    except Exception:  # noqa: BLE001 — любой невалидный токен = отказ
        return None
    if payload.get("type") not in (None, "access"):
        return None
    sub = payload.get("sub")
    return str(sub) if sub is not None else None


async def default_device_ids(user_id: str) -> set[str]:
    """Устройства пользователя. ЗАМЕНИТЕ на запрос к вашей БД/репозиторию."""
    from sqlalchemy import text
    from sqlalchemy.ext.asyncio import create_async_engine

    global _engine
    if _engine is None:
        _engine = create_async_engine(os.environ["DATABASE_URL"])
    async with _engine.connect() as conn:
        rows = await conn.execute(
            text("SELECT id FROM devices WHERE owner_id = :uid"), {"uid": user_id}
        )
        return {str(r[0]) for r in rows}


_engine = None
decode_token: TokenDecoder = default_decode_token
device_ids_for_user: DeviceLookup = default_device_ids


def configure(*, decoder: TokenDecoder | None = None, lookup: DeviceLookup | None = None) -> None:
    global decode_token, device_ids_for_user
    if decoder:
        decode_token = decoder
    if lookup:
        device_ids_for_user = lookup


# --------------------------------------------------------------------------- hub

class Hub:
    """Локальные подключения этого инстанса и их подписки."""

    def __init__(self) -> None:
        self.subs: dict[WebSocket, set[str]] = {}
        self.by_device: dict[str, set[WebSocket]] = defaultdict(set)
        # Lab 11: алерты идут всему арендатору, без подписки на устройства
        self.by_tenant: dict[str, set[WebSocket]] = defaultdict(set)
        self.delivered = 0

    def add(self, ws: WebSocket) -> None:
        self.subs[ws] = set()

    def join_tenant(self, ws: WebSocket, tenant: str) -> None:
        self.by_tenant[tenant].add(ws)

    def remove(self, ws: WebSocket) -> None:
        for t in list(self.by_tenant):
            self.by_tenant[t].discard(ws)
            if not self.by_tenant[t]:
                del self.by_tenant[t]
        for d in self.subs.pop(ws, set()):
            self.by_device[d].discard(ws)
            if not self.by_device[d]:
                del self.by_device[d]

    def subscribe(self, ws: WebSocket, ids: Iterable[str]) -> None:
        for d in ids:
            self.subs[ws].add(d)
            self.by_device[d].add(ws)

    def unsubscribe(self, ws: WebSocket, ids: Iterable[str]) -> None:
        for d in ids:
            self.subs[ws].discard(d)
            self.by_device[d].discard(ws)

    async def deliver(self, msg: dict) -> None:
        if msg.get("type") == "alert":
            targets = list(self.by_tenant.get(str(msg.get("tenant", "")), ()))
            msg = {k: v for k, v in msg.items() if k != "tenant"}
        else:
            device = str(msg.get("device_id", ""))
            targets = list(self.by_device.get(device, ()))
        if not targets:
            return
        text = json.dumps(msg, ensure_ascii=False)
        for ws in targets:
            try:
                await ws.send_text(text)
                self.delivered += 1
            except Exception:  # noqa: BLE001 — мёртвое соединение
                self.remove(ws)


hub = Hub()


# --------------------------------------------------------------------------- fan-out

class LocalFanout:
    """Один инстанс без Redis (dev/тесты)."""

    async def publish(self, channel: str, msg: dict) -> None:
        await hub.deliver(msg)


class RedisFanout:
    def __init__(self, url: str) -> None:
        import redis.asyncio as redis

        self.redis = redis.from_url(url)
        self._task: asyncio.Task | None = None

    async def start(self) -> None:
        pubsub = self.redis.pubsub()
        await pubsub.psubscribe("telemetry:*", "status:*", "alert:*")

        async def loop() -> None:
            async for m in pubsub.listen():
                if m.get("type") != "pmessage":
                    continue
                try:
                    await hub.deliver(json.loads(m["data"]))
                except Exception:  # noqa: BLE001
                    log.exception("fan-out message failed")

        self._task = asyncio.create_task(loop())

    async def publish(self, channel: str, msg: dict) -> None:
        await self.redis.publish(channel, json.dumps(msg, ensure_ascii=False))

    async def stop(self) -> None:
        if self._task:
            self._task.cancel()
        await self.redis.aclose()


fanout: LocalFanout | RedisFanout = LocalFanout()


async def start_fanout(redis_url: str | None) -> None:
    global fanout
    if redis_url:
        rf = RedisFanout(redis_url)
        await rf.start()
        fanout = rf


async def stop_fanout() -> None:
    if isinstance(fanout, RedisFanout):
        await fanout.stop()


async def publish_telemetry(point: dict) -> None:
    """Вызывать из ingest после записи в БД. server_ts — для замера latency."""
    msg = {"type": "telemetry", **point, "server_ts": now_iso()}
    await fanout.publish(f"telemetry:{point['device_id']}", msg)


async def publish_status(device_id: str, status: str, ts: str | None = None) -> None:
    msg = {"type": "status", "device_id": device_id, "status": status,
           "ts": ts or now_iso(), "server_ts": now_iso()}
    await fanout.publish(f"status:{device_id}", msg)


async def publish_alert(tenant: str, alert: dict) -> None:
    """Lab 11: алерт всем WS-клиентам арендатора (in-app баннер и резерв FCM)."""
    msg = {"type": "alert", "tenant": tenant, **alert, "server_ts": now_iso()}
    await fanout.publish(f"alert:{tenant}", msg)


# --------------------------------------------------------------------------- endpoint

@router.websocket("/ws/telemetry")
async def ws_telemetry(ws: WebSocket) -> None:
    await ws.accept()
    # Токен предпочтительно первым сообщением: query-параметр попадает в
    # access-логи прокси/балансировщика. Query оставлен для совместимости.
    token = ws.query_params.get("token")
    try:
        if not token:
            first = await asyncio.wait_for(ws.receive_json(), timeout=AUTH_TIMEOUT_S)
            if isinstance(first, dict) and first.get("op") == "auth":
                token = first.get("token")
    except (asyncio.TimeoutError, WebSocketDisconnect, ValueError):
        token = None

    user_id = await decode_token(token) if token else None
    if not user_id:
        await ws.send_json({"type": "error", "code": "unauthorized", "message": "invalid token"})
        await ws.close(code=CLOSE_UNAUTHORIZED)
        return

    allowed = await device_ids_for_user(user_id)
    hub.add(ws)
    hub.join_tenant(ws, user_id)   # user_id здесь — tenant из токена (wiring._principal)

    async def pinger() -> None:
        while True:
            await asyncio.sleep(PING_INTERVAL_S)
            await ws.send_json({"type": "ping", "server_ts": now_iso()})

    ping_task = asyncio.create_task(pinger())
    try:
        while True:
            msg = await ws.receive_json()
            if not isinstance(msg, dict):
                continue
            op = msg.get("op")
            ids = [str(x) for x in msg.get("device_ids", []) if x is not None]
            if op == "subscribe":
                if any(d not in allowed for d in ids):   # новое устройство (auto-provisioning)
                    allowed = await device_ids_for_user(user_id)
                # Проверка владения: чужие id молча не подписываем (BOLA).
                own = [d for d in ids if d in allowed]
                rejected = [d for d in ids if d not in allowed]
                room = MAX_SUBSCRIPTIONS - len(hub.subs[ws])
                accepted = [d for d in own if d not in hub.subs[ws]][: max(room, 0)]
                over = [d for d in own if d not in accepted and d not in hub.subs[ws]]
                hub.subscribe(ws, accepted)
                await ws.send_json({
                    "type": "subscribed",
                    "device_ids": sorted(hub.subs[ws]),
                    "rejected": rejected,
                    "over_limit": over,
                })
            elif op == "unsubscribe":
                hub.unsubscribe(ws, ids)
                await ws.send_json({"type": "subscribed", "device_ids": sorted(hub.subs[ws]),
                                    "rejected": [], "over_limit": []})
            elif op in ("pong", "auth"):
                pass
            else:
                await ws.send_json({"type": "error", "code": "bad_op", "message": str(op)})
    except WebSocketDisconnect:
        pass
    finally:
        ping_task.cancel()
        hub.remove(ws)

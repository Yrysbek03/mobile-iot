"""pytest backend_patches/tests/test_ws_hub.py  (pip install fastapi httpx pytest)"""
import asyncio
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from fastapi import FastAPI  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app.realtime import ws_hub  # noqa: E402


async def fake_decode(token: str):
    return {"tok-u1": "u1", "tok-u2": "u2"}.get(token)


async def fake_devices(user_id: str):
    return {"u1": {"d1", "d2"}, "u2": {"d9"}}[user_id]


ws_hub.configure(decoder=fake_decode, lookup=fake_devices)
app = FastAPI()
app.include_router(ws_hub.router)


def publish(point):
    asyncio.run(ws_hub.publish_telemetry(point))


def test_unauthorized_closed():
    client = TestClient(app)
    with client.websocket_connect("/ws/telemetry") as ws:
        ws.send_json({"op": "auth", "token": "bad"})
        msg = ws.receive_json()
        assert msg["code"] == "unauthorized"


def test_subscribe_only_own_devices_and_deliver():
    client = TestClient(app)
    with client.websocket_connect("/ws/telemetry") as ws:
        ws.send_json({"op": "auth", "token": "tok-u1"})
        ws.send_json({"op": "subscribe", "device_ids": ["d1", "d9"]})
        ack = ws.receive_json()
        assert ack["device_ids"] == ["d1"]
        assert ack["rejected"] == ["d9"]  # чужое устройство — отказ (BOLA)
        assert len(ws_hub.hub.by_device["d1"]) == 1


def test_limit_50():
    async def many(user_id):
        return {f"x{i}" for i in range(80)}

    ws_hub.configure(lookup=many)
    try:
        client = TestClient(app)
        with client.websocket_connect("/ws/telemetry") as ws:
            ws.send_json({"op": "auth", "token": "tok-u1"})
            ws.send_json({"op": "subscribe", "device_ids": [f"x{i}" for i in range(80)]})
            ack = ws.receive_json()
            assert len(ack["device_ids"]) == 50
            assert len(ack["over_limit"]) == 30
    finally:
        ws_hub.configure(lookup=fake_devices)


def test_hub_routing_unit():
    class FakeWS:
        def __init__(self):
            self.sent = []

        async def send_text(self, t):
            self.sent.append(t)

    h = ws_hub.Hub()
    a, b = FakeWS(), FakeWS()
    h.add(a)
    h.add(b)
    h.subscribe(a, ["d1"])
    h.subscribe(b, ["d2"])
    asyncio.run(h.deliver({"device_id": "d1", "value": 1}))
    assert len(a.sent) == 1 and len(b.sent) == 0
    h.remove(a)
    assert "d1" not in h.by_device

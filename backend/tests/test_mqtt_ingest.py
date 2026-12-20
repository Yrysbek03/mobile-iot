"""Final: неизвестное устройство при MQTT_AUTO_PROVISION=false не попадает в ingest.

Найдено при подготовке threat model: ACL пинит только device_key (%u), тенант задаёт топик,
поэтому dev-007 с валидной учёткой публиковал в tenants/t2/... и появлялся у чужого арендатора.
"""
import asyncio

from app import mqtt as m


def test_unknown_device_message_is_dropped(monkeypatch):
    bridge = m.MqttBridge()
    seen = []

    async def no_device(tenant, key):
        seen.append((tenant, key))
        return None

    async def must_not_run(*_a, **_k):
        raise AssertionError("ingest для неизвестного устройства не должен вызываться")

    monkeypatch.setattr(bridge, "_device_id", no_device)
    monkeypatch.setattr(bridge, "_on_telemetry", must_not_run)
    monkeypatch.setattr(bridge, "_on_status", must_not_run)
    payload = b'{"device_id":"dev-007","metric":"temperature","value":99.9,"ts":"2026-12-20T00:00:00Z"}'
    asyncio.run(bridge._handle("tenants/t2/devices/dev-007/telemetry", payload))
    asyncio.run(bridge._handle("tenants/t2/devices/dev-007/status", b'{"online":true}'))
    assert seen == [("t2", "dev-007"), ("t2", "dev-007")]


def test_auto_provision_flag_defaults_on_for_stand_and_can_be_disabled(monkeypatch):
    assert m.settings.mqtt_auto_provision is True        # стенд: dev-000…, push-*, b-dev
    monkeypatch.setenv("MQTT_AUTO_PROVISION", "false")
    from app.config import Settings
    assert Settings().mqtt_auto_provision is False        # production

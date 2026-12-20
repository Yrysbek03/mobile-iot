"""Lab 10: формат QR, CRC-8, сравнение секретов, состояние синхронизации (без БД)."""
import uuid
from datetime import datetime, timedelta, timezone

from app import provisioning as pv

UTC = timezone.utc
DEV = uuid.UUID("3f2b8c1e-7a4d-4e9b-9c0a-1b2c3d4e5f60")


def test_crc8_smbus_check_value():
    # Контрольное значение CRC-8/SMBUS из каталога CRC: "123456789" -> 0xF4
    assert pv.crc8(b"123456789") == 0xF4


def test_qr_payload_format_and_crc():
    qr = pv.qr_payload(DEV, "s3cr3t-Value_x", "ENV-1")
    assert qr.startswith("MIOT:1|")
    parts = qr[len("MIOT:"):].split("|")
    assert parts[:4] == ["1", str(DEV), "s3cr3t-Value_x", "ENV-1"]
    assert int(parts[4], 16) == pv.crc8("|".join(parts[:4]).encode())


def test_claim_secret_has_no_separator_and_enough_entropy():
    for _ in range(200):
        s = pv.new_claim_secret()
        assert "|" not in s and len(s) >= 22


def test_digest_eq():
    h = pv.sha256_hex("abc")
    assert pv.digest_eq(h, "abc")
    assert not pv.digest_eq(h, "abd")
    assert not pv.digest_eq(None, "abc")


def test_sync_state_all_branches():
    now = datetime(2026, 11, 15, 12, 0, tzinfo=UTC)
    fresh, stale = now - timedelta(seconds=5), now - timedelta(seconds=90)
    d = {"telemetry_interval": 5, "version": 3}

    assert pv.sync_state({}, {}, True, None, now) == ("synced", None)
    assert pv.sync_state(d, {"version": 3}, True, fresh, now) == ("synced", None)
    assert pv.sync_state(d, {"version": 2}, True, fresh, now) == ("applying", None)
    assert pv.sync_state(d, {"version": 2}, False, fresh, now) == ("queued", None)
    assert pv.sync_state(d, {"version": 2}, True, stale, now) == ("timeout", "no_report")
    assert pv.sync_state(d, {"version": 2, "rejected_version": 3,
                             "error": "interval_out_of_range"}, True, fresh, now) \
        == ("rejected", "interval_out_of_range")
    # отказ от СТАРОЙ версии не делает новую «отклонённой»
    assert pv.sync_state(d, {"version": 1, "rejected_version": 2}, True, fresh, now)[0] \
        == "applying"

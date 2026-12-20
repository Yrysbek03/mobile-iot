"""Lab 12: курсор pull, TTL команд, конфликты конфигурации, LWW имени (без БД).

Тесты написаны по таблице docs/architecture/offline-sync.md до реализации app/sync.py.
"""
import uuid
from datetime import datetime, timedelta, timezone

import pytest

from app import sync as s

UTC = timezone.utc
NOW = datetime(2026, 12, 8, 12, 0, tzinfo=UTC)


# ------------------------------------------------------------------ курсор
def test_cursor_roundtrip_keeps_keyset_position_per_entity():
    pos = {
        "devices": (NOW, str(uuid.UUID(int=1))),
        "commands": (NOW - timedelta(seconds=3), str(uuid.UUID(int=2))),
        "alerts": (NOW - timedelta(minutes=1), "42"),
    }
    cur = s.encode_cursor(pos)
    assert isinstance(cur, str) and "=" not in cur          # url-safe, без padding
    assert s.decode_cursor(cur) == pos


def test_empty_cursor_means_full_sync():
    assert s.decode_cursor(None) == {}
    assert s.decode_cursor("") == {}


@pytest.mark.parametrize("bad", ["%%%", "bm90LWpzb24", s.encode_cursor({})[:-1] + "!",
                                 "eyJkIjogWzEsIDJdfQ"])
def test_garbage_cursor_is_rejected(bad):
    with pytest.raises(s.BadCursor):
        s.decode_cursor(bad)


def test_advance_keeps_old_position_when_entity_had_no_rows():
    old = {"devices": (NOW, "a")}
    new = s.advance(old, "commands", [(NOW, "c1"), (NOW + timedelta(seconds=1), "c2")])
    assert new["devices"] == (NOW, "a")
    assert new["commands"] == (NOW + timedelta(seconds=1), "c2")
    assert s.advance(new, "alerts", []) == new


# ------------------------------------------------------------------ TTL команд
def test_command_without_expires_at_keeps_ttl():
    assert s.command_ttl_left(None, NOW, 60) == 60


def test_expired_command_is_rejected():
    # строка таблицы «включить реле»: 6 ч offline, TTL 120 с давно прошёл
    created = NOW - timedelta(hours=6)
    assert s.command_ttl_left(created + timedelta(seconds=120), NOW, 120) is None


def test_ttl_for_device_is_remaining_time_not_original():
    assert s.command_ttl_left(NOW + timedelta(seconds=87.4), NOW, 120) == 87
    # ttl_sec меньше остатка — берём меньшее
    assert s.command_ttl_left(NOW + timedelta(seconds=500), NOW, 60) == 60
    # меньше секунды осталось — это уже просрочка, а не ttl=0
    assert s.command_ttl_left(NOW + timedelta(milliseconds=300), NOW, 60) is None


def test_naive_expires_at_is_treated_as_utc():
    assert s.command_ttl_left((NOW + timedelta(seconds=30)).replace(tzinfo=None), NOW, 60) == 30


# ------------------------------------------------------------------ конфликты (4 случая)
SERVER = {"threshold_high": 30.0, "telemetry_interval": 10, "version": 5}


def test_case1_same_version_no_conflict():
    assert s.config_conflicts(SERVER, base_version=5, base={"threshold_high": 25.0},
                              changes={"threshold_high": 27.0}) == []


def test_case2_server_changed_other_field_merges():
    base = {"threshold_high": 30.0}                       # порог сервер не трогал
    assert s.config_conflicts(SERVER, base_version=4, base=base,
                              changes={"threshold_high": 27.0}) == []


def test_case3_server_changed_same_field_is_conflict():
    # owner поставил 30, а мы правили от 25 к 27
    assert s.config_conflicts(SERVER, base_version=4, base={"threshold_high": 25.0},
                              changes={"threshold_high": 27.0}) == ["threshold_high"]


def test_case4_same_change_on_both_sides_is_not_conflict():
    assert s.config_conflicts(SERVER, base_version=4, base={"threshold_high": 25.0},
                              changes={"threshold_high": 30.0}) == []


def test_without_base_version_old_clients_are_not_checked():
    assert s.config_conflicts(SERVER, base_version=None, base=None,
                              changes={"threshold_high": 27.0}) == []


def test_cleared_field_counts_as_none():
    server = {"version": 2}                               # порог сброшен на сервере
    assert s.config_conflicts(server, base_version=1, base={"threshold_low": 5.0},
                              changes={"threshold_low": 7.0}) == ["threshold_low"]


# ------------------------------------------------------------------ LWW имени
def test_rename_later_on_client_wins():
    assert s.name_wins(server_changed_at=NOW - timedelta(hours=2), client_changed_at=NOW)


def test_rename_later_on_server_wins_silently():
    assert not s.name_wins(server_changed_at=NOW, client_changed_at=NOW - timedelta(hours=2))


def test_rename_without_timestamps_is_plain_write():
    assert s.name_wins(server_changed_at=None, client_changed_at=NOW)
    assert s.name_wins(server_changed_at=NOW, client_changed_at=None)

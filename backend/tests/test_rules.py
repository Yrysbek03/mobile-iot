"""Lab 11: rule engine — гистерезис, delay_on, cooldown, аномалия, авария, offline."""
from datetime import datetime, timezone

from app import rules as r
from app.alerts import in_quiet_hours, wants_push

RULE = r.ThresholdRule(high=30.0, hysteresis=0.5, delay_on=30, cooldown=600)


def feed(values, rule=RULE, step=10.0):
    st, out = r.ThresholdState(), []
    for i, v in enumerate(values):
        ev = r.eval_threshold(st, rule, v, i * step, "temperature")
        if ev:
            out.append((i, ev.action))
    return out


def test_delay_on_ignores_short_spike():
    # 20 с выше порога (2 точки) — меньше delay_on 30 с
    assert feed([29, 31, 31, 29, 29]) == []


def test_raise_after_delay_and_clear_only_below_hysteresis():
    ev = feed([29, 31, 31, 31, 31, 29.8, 29.6, 29.4])
    assert ev == [(4, "raise"), (7, "clear")]  # 31 с ts=10, +30 с delay_on → ts=40   # 29.8 и 29.6 — ещё в полосе гистерезиса


def test_cooldown_suppresses_second_push():
    vals = [31] * 5 + [29] * 2 + [31] * 5          # второй инцидент через ~70 с
    assert [a for _, a in feed(vals)] == ["raise", "clear"]   # второй raise подавлен cooldown


def test_low_threshold():
    rule = r.ThresholdRule(low=5.0, hysteresis=0.5, delay_on=0, cooldown=0)
    assert feed([6, 4.9, 5.2, 5.6], rule) == [(1, "raise"), (3, "clear")]


def test_anomaly_needs_warmup_and_fires_on_spike():
    st = r.AnomalyState()
    evs = [r.eval_anomaly(st, 22 + (i % 3) * 0.1, i, "temperature") for i in range(40)]
    assert not any(evs)
    ev = r.eval_anomaly(st, 35.0, 41, "temperature")
    assert ev and ev.type == "anomaly" and ev.detail["z"] > 4
    # выброс не «учится»: следующий такой же снова аномалия, но cooldown
    assert r.eval_anomaly(st, 35.0, 42, "temperature") is None


def test_critical_immediate_and_clear():
    st = r.DeviceRules()
    ev = r.evaluate_point(st, RULE, "leak", 1, 0)
    assert [(e.type, e.action, e.level) for e in ev] == [("critical", "raise", "critical")]
    assert r.evaluate_point(st, RULE, "leak", 1, 5) == []          # не дублируется
    assert r.evaluate_point(st, RULE, "leak", 0, 9)[0].action == "clear"


def test_offline_grace_and_online():
    st = r.DeviceRules()
    assert r.eval_presence(st, False, 0) is None
    assert r.eval_presence(st, False, 30) is None                 # короткий обрыв
    assert r.eval_presence(st, False, 61).type == "offline"
    assert r.eval_presence(st, False, 120) is None                # один раз
    assert r.eval_presence(st, True, 130).type == "online"
    st2 = r.DeviceRules()
    r.eval_presence(st2, False, 0)
    assert r.eval_presence(st2, True, 20) is None                 # вернулся в грейс — тишина


def test_dedup_key_and_stable_notification_id():
    k = r.dedup_key("threshold", "dev-001", "temperature")
    assert k == "threshold:dev-001:temperature"
    assert r.notification_id(k) == r.notification_id(k) < 2 ** 31
    # «снова в сети» заменяет уведомление «не в сети»
    assert r.dedup_key("online", "d", None) == r.dedup_key("offline", "d", None)


def test_prefs_quiet_hours_and_critical():
    night = datetime(2026, 11, 15, 18, 30, tzinfo=timezone.utc)   # 00:30 при UTC+6
    prefs = {"disabled": ["info"], "quiet": {"start": "23:00", "end": "07:00", "tz_offset_min": 360}}
    assert in_quiet_hours(prefs, night)
    assert not wants_push(prefs, "warning", "threshold_warning", night)
    assert wants_push(prefs, "critical", "critical_alert", night)
    day = datetime(2026, 11, 15, 6, 0, tzinfo=timezone.utc)       # 12:00 местного
    assert wants_push(prefs, "warning", "threshold_warning", day)
    assert not wants_push(prefs, "info", "info", day)

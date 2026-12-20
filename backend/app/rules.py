"""Lab 11: rule engine — чистая логика без БД и сети (тестируется и считается офлайн).

Четыре типа событий (п. 6):
  threshold  — порог температуры: гистерезис + delay_on + cooldown;
  offline    — LWT/«нет данных» + грейс-период;
  anomaly    — EWMA z-score;
  critical   — авария (утечка/дым/газ): сразу, без задержек, с эскалацией.

Движок возвращает «сырые» события Event; что с ними делать (сохранить,
дедуплицировать, разослать push) — решает app/alerts.py.
"""
import math
import zlib
from dataclasses import dataclass, field

# ------------------------------------------------------------------ события
INFO, WARNING, CRITICAL = "info", "warning", "critical"

# тип события -> Android notification channel
CHANNEL = {
    "threshold": "threshold_warning",
    "offline": "device_status",
    "online": "device_status",
    "anomaly": "info",
    "critical": "critical_alert",
}
CRITICAL_METRICS = {"leak", "smoke", "gas"}


@dataclass
class Event:
    type: str            # threshold | offline | online | anomaly | critical
    action: str          # raise | clear
    level: str
    metric: str | None
    value: float | None
    ts: float
    detail: dict = field(default_factory=dict)

    @property
    def channel(self) -> str:
        return CHANNEL[self.type]


def dedup_key(event_type: str, device_key: str, metric: str | None) -> str:
    """Один и тот же «инцидент» = один ключ: повтор обновляет уведомление."""
    kind = "offline" if event_type == "online" else event_type
    return f"{kind}:{device_key}:{metric or '-'}"


def notification_id(key: str) -> int:
    """Стабильный int32 из dedup_key: Android заменяет уведомление с тем же id,
    а не плодит 200 новых (типичная ошибка №4 — случайный id)."""
    return zlib.crc32(key.encode()) & 0x7FFFFFFF


# ------------------------------------------------------------------ порог
@dataclass
class ThresholdRule:
    high: float | None = None
    low: float | None = None
    hysteresis: float = 0.5        # сброс только после возврата на 0.5 ниже порога
    delay_on: float = 30.0         # условие должно держаться 30 с
    cooldown: float = 600.0        # не чаще одного push за 10 мин на инцидент


@dataclass
class ThresholdState:
    active: str | None = None      # None | "high" | "low"
    pending: str | None = None
    pending_since: float | None = None
    last_fired: float | None = None


def eval_threshold(st: ThresholdState, rule: ThresholdRule, value: float, ts: float,
                   metric: str) -> Event | None:
    side = None
    if rule.high is not None and value > rule.high:
        side = "high"
    elif rule.low is not None and value < rule.low:
        side = "low"

    if st.active:
        # Выход из тревоги — только за полосой гистерезиса
        limit = rule.high if st.active == "high" else rule.low
        back = (value < limit - rule.hysteresis) if st.active == "high" \
            else (value > limit + rule.hysteresis)
        if back:
            prev, st.active, st.pending, st.pending_since = st.active, None, None, None
            return Event("threshold", "clear", WARNING, metric, value, ts, {"side": prev})
        return None

    if side is None:
        st.pending, st.pending_since = None, None
        return None
    if st.pending != side:
        st.pending, st.pending_since = side, ts
    if ts - st.pending_since < rule.delay_on:
        return None
    st.active = side
    if st.last_fired is not None and ts - st.last_fired < rule.cooldown:
        return None          # инцидент зафиксирован, но push подавлен cooldown
    st.last_fired = ts
    return Event("threshold", "raise", WARNING, metric, value, ts,
                 {"side": side, "limit": rule.high if side == "high" else rule.low})


# ------------------------------------------------------------------ аномалия
@dataclass
class AnomalyState:
    mean: float = 0.0
    var: float = 0.0
    n: int = 0
    last_fired: float | None = None


def eval_anomaly(st: AnomalyState, value: float, ts: float, metric: str, *,
                 alpha: float = 0.05, z_limit: float = 4.0, warmup: int = 30,
                 cooldown: float = 1800.0, min_std: float = 0.05) -> Event | None:
    """EWMA среднего и дисперсии; z считается ДО обновления — выброс не
    «размывает» сам себя."""
    event = None
    if st.n >= warmup:
        std = max(math.sqrt(st.var), min_std)
        z = (value - st.mean) / std
        if abs(z) >= z_limit and (st.last_fired is None or ts - st.last_fired >= cooldown):
            st.last_fired = ts
            event = Event("anomaly", "raise", INFO, metric, value, ts,
                          {"z": round(z, 1), "expected": round(st.mean, 2)})
        if abs(z) >= z_limit:
            return event     # выброс не учим
    if st.n == 0:
        st.mean = value
    else:
        diff = value - st.mean
        st.mean += alpha * diff
        st.var = (1 - alpha) * (st.var + alpha * diff * diff)
    st.n += 1
    return event


# ------------------------------------------------------------------ авария
def eval_critical(active: bool, metric: str, value: float, ts: float) -> Event | None:
    if metric not in CRITICAL_METRICS:
        return None
    if value >= 1 and not active:
        return Event("critical", "raise", CRITICAL, metric, value, ts)
    if value < 1 and active:
        return Event("critical", "clear", CRITICAL, metric, value, ts)
    return None


# ------------------------------------------------------------------ состояние устройства
@dataclass
class DeviceRules:
    thresholds: dict[str, ThresholdState] = field(default_factory=dict)
    anomalies: dict[str, AnomalyState] = field(default_factory=dict)
    critical: set[str] = field(default_factory=set)
    offline_since: float | None = None
    offline_reported: bool = False


def evaluate_point(state: DeviceRules, rule: ThresholdRule, metric: str, value: float,
                   ts: float, anomaly_metrics: set[str] = frozenset({"temperature", "humidity"})
                   ) -> list[Event]:
    events: list[Event] = []
    ev = eval_critical(metric in state.critical, metric, value, ts)
    if ev:
        (state.critical.add if ev.action == "raise" else state.critical.discard)(metric)
        events.append(ev)
    if metric == "temperature" and (rule.high is not None or rule.low is not None):
        ev = eval_threshold(state.thresholds.setdefault(metric, ThresholdState()),
                            rule, value, ts, metric)
        if ev:
            events.append(ev)
    if metric in anomaly_metrics:
        ev = eval_anomaly(state.anomalies.setdefault(metric, AnomalyState()), value, ts, metric)
        if ev:
            events.append(ev)
    return events


def eval_presence(state: DeviceRules, online: bool, ts: float, grace: float = 60.0
                  ) -> Event | None:
    """Вызывается на смену статуса и периодически (tick). LWT приходит и при
    коротком обрыве Wi-Fi — грейс-период не будит пользователя из-за 10 секунд."""
    if online:
        state.offline_since = None
        if state.offline_reported:
            state.offline_reported = False
            return Event("online", "clear", INFO, None, None, ts)
        return None
    if state.offline_since is None:
        state.offline_since = ts
    if not state.offline_reported and ts - state.offline_since >= grace:
        state.offline_reported = True
        return Event("offline", "raise", WARNING, None, None, ts,
                     {"since": state.offline_since})
    return None

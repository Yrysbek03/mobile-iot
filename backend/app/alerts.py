"""Lab 11: сервис алертов — rule engine → инцидент в БД → push/WebSocket.

Поток (диаграмма 12.1): MQTT ingest → AlertService.on_points/on_status →
rules.* → Event → _apply (дедупликация по dedup_key) → _deliver:
  * FCM data-only на токены пользователей арендатора с учётом их настроек;
  * WebSocket {"type":"alert"} всем подключённым клиентам арендатора.

Состояние правил — в памяти одного инстанса (того, что читает MQTT). При
нескольких ingest-воркерах его нужно вынести в Redis (как в лекции, 8.1).
"""
import asyncio
import logging
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

from sqlalchemy import delete, select, update

from app import push, rules
from app.db import SessionLocal
from app.models import Alert, Device, PushToken, User
from app.realtime import ws_hub

log = logging.getLogger("miot.alerts")
UTC = timezone.utc

ESCALATE_AFTER = timedelta(seconds=120)   # критичная не подтверждена → повтор
MAX_ESCALATIONS = 3
DEVICE_CACHE_TTL = 30.0
SILENCE_FACTOR = 3                        # нет данных 3 интервала → считаем offline

METRIC_RU = {"temperature": "Температура", "humidity": "Влажность", "leak": "Протечка",
             "smoke": "Дым", "gas": "Газ"}
CRITICAL_RU = {"leak": "Обнаружена протечка воды", "smoke": "Обнаружен дым",
               "gas": "Обнаружена утечка газа"}


@dataclass
class DeviceInfo:
    id: uuid.UUID
    tenant_id: uuid.UUID
    key: str
    name: str
    rule: rules.ThresholdRule
    interval: float
    loaded: float


def _num(v):
    return float(v) if isinstance(v, (int, float)) else None


def in_quiet_hours(prefs: dict, now: datetime) -> bool:
    q = (prefs or {}).get("quiet") or {}
    try:
        sh, sm = map(int, q["start"].split(":"))
        eh, em = map(int, q["end"].split(":"))
    except (KeyError, ValueError, AttributeError):
        return False
    local = now + timedelta(minutes=int(q.get("tz_offset_min", 0)))
    m, s, e = local.hour * 60 + local.minute, sh * 60 + sm, eh * 60 + em
    return s <= m < e if s <= e else (m >= s or m < e)   # через полночь


def wants_push(prefs: dict, level: str, channel: str, now: datetime) -> bool:
    """Критичные нельзя выключить ни типом, ни тихими часами."""
    if level == "critical":
        return True
    if channel in set((prefs or {}).get("disabled") or []):
        return False
    return not in_quiet_hours(prefs, now)


def texts(ev: rules.Event, d: DeviceInfo, count: int = 1) -> tuple[str, str]:
    name = d.name
    if ev.type == "threshold":
        side = ev.detail.get("side")
        lim = ev.detail.get("limit")
        word = "выше" if side == "high" else "ниже"
        return (f"{name}: температура {word} нормы",
                f"{ev.value:.1f} °C — порог {lim:g} °C" + (f" · повторилось {count} раз" if count > 1 else ""))
    if ev.type == "offline":
        return f"{name} не в сети", "Устройство не выходит на связь больше минуты."
    if ev.type == "online":
        return f"{name} снова в сети", "Связь с устройством восстановлена."
    if ev.type == "anomaly":
        return (f"{name}: необычные показания",
                f"{METRIC_RU.get(ev.metric, ev.metric)} {ev.value:g} при обычных ~{ev.detail.get('expected')}")
    if ev.type == "critical":
        return f"АВАРИЯ: {CRITICAL_RU.get(ev.metric, ev.metric)}", f"{name}. Проверьте помещение немедленно."
    return name, ev.type


class AlertService:
    def __init__(self) -> None:
        self.states: dict[uuid.UUID, rules.DeviceRules] = {}
        self.devices: dict[uuid.UUID, DeviceInfo] = {}
        self.last_seen: dict[uuid.UUID, float] = {}
        self._task: asyncio.Task | None = None
        self.stats = {"events": 0, "pushes": 0, "suppressed": 0}

    # ------------------------------------------------------------ жизненный цикл
    def start(self) -> None:
        self._task = asyncio.create_task(self._ticker(), name="alerts-ticker")

    async def stop(self) -> None:
        if self._task:
            self._task.cancel()

    async def _ticker(self) -> None:
        while True:
            await asyncio.sleep(10)
            try:
                await self.tick()
            except Exception:  # noqa: BLE001
                log.exception("alerts tick failed")

    # ------------------------------------------------------------ устройства
    async def _device(self, device_id: uuid.UUID) -> DeviceInfo | None:
        d = self.devices.get(device_id)
        if d and time.monotonic() - d.loaded < DEVICE_CACHE_TTL:
            return d
        async with SessionLocal() as s:
            dev = await s.get(Device, device_id)
        if dev is None or dev.tenant_id is None:
            return None
        cfg = dev.config_desired or {}
        d = DeviceInfo(dev.id, dev.tenant_id, dev.device_key, dev.name,
                       rules.ThresholdRule(high=_num(cfg.get("threshold_high")),
                                           low=_num(cfg.get("threshold_low"))),
                       _num(cfg.get("telemetry_interval")) or 10.0, time.monotonic())
        self.devices[device_id] = d
        return d

    def invalidate(self, device_id: uuid.UUID) -> None:
        self.devices.pop(device_id, None)

    # ------------------------------------------------------------ входы
    async def on_points(self, device_id: uuid.UUID, points: list[dict]) -> None:
        d = await self._device(device_id)
        if d is None:
            return
        st = self.states.setdefault(device_id, rules.DeviceRules())
        now = time.time()
        self.last_seen[device_id] = now
        if st.offline_since is not None:          # данные пошли — значит в сети
            ev = rules.eval_presence(st, True, now)
            if ev:
                await self._apply(ev, d)
        for p in points:
            v = _num(p.get("value"))
            if v is None or "metric" not in p:
                continue
            for ev in rules.evaluate_point(st, d.rule, str(p["metric"]), v, now):
                await self._apply(ev, d)

    async def on_status(self, device_id: uuid.UUID, online: bool) -> None:
        d = await self._device(device_id)
        if d is None:
            return
        st = self.states.setdefault(device_id, rules.DeviceRules())
        ev = rules.eval_presence(st, online, time.time())
        if ev:
            await self._apply(ev, d)

    async def tick(self) -> None:
        now = time.time()
        # 1) молчащие устройства: LWT мог не дойти (брокер перезапускался)
        for device_id, seen in list(self.last_seen.items()):
            d = self.devices.get(device_id)
            st = self.states.get(device_id)
            if d is None or st is None:
                continue
            if now - seen > SILENCE_FACTOR * d.interval and st.offline_since is None:
                st.offline_since = seen
            if st.offline_since is not None:
                ev = rules.eval_presence(st, False, now)
                if ev:
                    await self._apply(ev, d)
        # 2) эскалация неподтверждённых критичных
        cutoff = datetime.now(UTC) - ESCALATE_AFTER
        async with SessionLocal() as s:
            rows = (await s.scalars(select(Alert).where(
                Alert.state == "active", Alert.level == "critical", Alert.acked_at.is_(None),
                Alert.escalations < MAX_ESCALATIONS, Alert.last_ts < cutoff))).all()
            for a in rows:
                a.escalations += 1
                a.last_ts = datetime.now(UTC)
                a.detail = {**(a.detail or {}), "escalated": a.escalations}
            await s.commit()
        for a in rows:
            d = await self._device(a.device_id)
            if d:
                log.warning("ЭСКАЛАЦИЯ #%d алерта %s (%s): второй канал — SMS/звонок дежурному "
                            "(на стенде — только лог)", a.escalations, a.id, a.dedup_key)
                await self._deliver(a, d, escalation=True)

    # ------------------------------------------------------------ инцидент
    async def _apply(self, ev: rules.Event, d: DeviceInfo) -> None:
        self.stats["events"] += 1
        key = rules.dedup_key(ev.type, d.key, ev.metric)
        now = datetime.now(UTC)
        async with SessionLocal() as s:
            active = await s.scalar(select(Alert).where(Alert.dedup_key == key,
                                                        Alert.state == "active"))
            if ev.action == "clear":
                if active is None:
                    return
                active.state, active.resolved_at, active.last_ts = "resolved", now, now
                if ev.type == "online":   # то же уведомление меняется на «снова в сети»
                    title, body = texts(ev, d)
                    active.title, active.body, active.level, active.channel = title, body, "info", ev.channel
                    await s.commit()
                    await self._deliver(active, d)
                else:
                    await s.commit()
                    await self._ws(active, d)
                log.info("resolved %s", key)
                return
            if active is not None:
                active.count += 1
                active.last_ts, active.value = now, ev.value
                active.title, active.body = texts(ev, d, active.count)
                alert = active
            else:
                title, body = texts(ev, d)
                alert = Alert(tenant_id=d.tenant_id, device_id=d.id, type=ev.type, level=ev.level,
                              channel=ev.channel, title=title, body=body, metric=ev.metric,
                              value=ev.value, dedup_key=key,
                              notification_id=rules.notification_id(key), detail=ev.detail,
                              first_ts=now, last_ts=now)
                s.add(alert)
            await s.commit()
            await s.refresh(alert)
        log.info("alert %s %s (count %d)", alert.id, key, alert.count)
        await self._deliver(alert, d)

    def payload(self, a: Alert, d: DeviceInfo, escalation: bool = False) -> dict[str, str]:
        return {
            "type": "alert", "alert_id": str(a.id), "alert_type": a.type, "level": a.level,
            "channel": a.channel, "title": ("🔁 " if escalation else "") + a.title, "body": a.body,
            "device_id": d.key, "device_name": d.name, "dedup_key": a.dedup_key,
            "notification_id": str(a.notification_id), "count": str(a.count),
            "state": a.state, "route": f"/devices/{d.key}",
            "ts": a.last_ts.isoformat(), "escalation": str(a.escalations if escalation else 0),
        }

    async def _ws(self, a: Alert, d: DeviceInfo, pushed: bool = False) -> None:
        await ws_hub.publish_alert(str(d.tenant_id), {**self.payload(a, d), "pushed": pushed})

    async def _deliver(self, a: Alert, d: DeviceInfo, escalation: bool = False) -> None:
        now = datetime.now(UTC)
        data = self.payload(a, d, escalation)
        async with SessionLocal() as s:
            rows = (await s.execute(
                select(PushToken.token, User.notification_prefs)
                .join(User, User.id == PushToken.user_id)
                .where(User.tenant_id == d.tenant_id, User.is_active.is_(True),
                       PushToken.transport == "fcm"))).all()
        tokens = [t for t, prefs in rows if wants_push(prefs, a.level, a.channel, now)]
        self.stats["suppressed"] += len(rows) - len(tokens)
        dead = await push.send(tokens, data, a.level)
        sent = len(tokens) - len(dead) if push.enabled() else 0
        self.stats["pushes"] += sent
        async with SessionLocal() as s:
            await s.execute(update(Alert).where(Alert.id == a.id)
                            .values(pushes=Alert.pushes + sent))
            if dead:
                await s.execute(delete(PushToken).where(PushToken.token.in_(dead)))
            await s.commit()
        await ws_hub.publish_alert(str(d.tenant_id), {**data, "pushed": sent > 0})


service = AlertService()



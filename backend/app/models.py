"""Доменная модель стенда: арендатор → пользователь/устройство → телеметрия, команды."""
import uuid
from datetime import datetime

from sqlalchemy import (
    JSON, BigInteger, Boolean, DateTime, Float, ForeignKey, Identity, Index, String, UniqueConstraint, func,
)
from sqlalchemy.dialects.postgresql import JSONB, UUID as PgUUID
from sqlalchemy.orm import Mapped, mapped_column, relationship

from app.db import Base

JSONType = JSON().with_variant(JSONB(), "postgresql")


def _uuid_pk() -> Mapped[uuid.UUID]:
    return mapped_column(PgUUID(as_uuid=True), primary_key=True, default=uuid.uuid4)


class Tenant(Base):
    """Арендатор. Граница изоляции данных — всё остальное висит на tenant_id."""
    __tablename__ = "tenants"

    id: Mapped[uuid.UUID] = _uuid_pk()
    slug: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    name: Mapped[str] = mapped_column(String(128))
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )

    devices: Mapped[list["Device"]] = relationship(back_populates="tenant")


class User(Base):
    __tablename__ = "users"

    id: Mapped[uuid.UUID] = _uuid_pk()
    tenant_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("tenants.id", ondelete="CASCADE"), index=True
    )
    email: Mapped[str] = mapped_column(String(255), unique=True, index=True)
    password_hash: Mapped[str] = mapped_column(String(255))
    role: Mapped[str] = mapped_column(String(32), default="operator")
    is_active: Mapped[bool] = mapped_column(Boolean, default=True)
    # Lab 11: {"disabled": ["info", ...], "quiet": {"start": "23:00", "end": "07:00", "tz_offset_min": 360}}
    notification_prefs: Mapped[dict] = mapped_column(JSONType, default=dict)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )


class Device(Base):
    """Устройство. device_key — идентификатор из MQTT-топика (dev-000),
    id — внутренний UUID, который видит мобильный клиент."""
    __tablename__ = "devices"
    __table_args__ = (
        UniqueConstraint("tenant_id", "device_key", name="uq_devices_tenant_key"),
    )

    id: Mapped[uuid.UUID] = _uuid_pk()
    # None — устройство выпущено, но ещё никому не принадлежит (Lab 10)
    tenant_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("tenants.id", ondelete="CASCADE"), index=True
    )
    device_key: Mapped[str] = mapped_column(String(64), index=True)
    name: Mapped[str] = mapped_column(String(128))
    profile: Mapped[str] = mapped_column(String(32), default="env")
    online: Mapped[bool] = mapped_column(Boolean, default=False)
    relay: Mapped[bool] = mapped_column(Boolean, default=False)
    last_seen: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # digital twin: желаемая и фактическая конфигурация
    config_desired: Mapped[dict] = mapped_column(JSONType, default=dict)
    config_reported: Mapped[dict] = mapped_column(JSONType, default=dict)
    config_desired_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    # ---- Lab 10: жизненный цикл и provisioning
    # unclaimed -> active -> (unclaim / factory reset) -> unclaimed
    state: Mapped[str] = mapped_column(String(16), default="active", server_default="active")
    model: Mapped[str | None] = mapped_column(String(24))
    room: Mapped[str | None] = mapped_column(String(40))
    owner_id: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("users.id", ondelete="SET NULL"))
    # SHA-256 действующего секрета; после claim — хеш случайного значения,
    # которого не знает никто (наклейка больше не работает)
    claim_secret_hash: Mapped[str | None] = mapped_column(String(64))
    # хеш секрета с наклейки после claim: по нему отличаем «уже привязано»
    # от «неверный код», но привязать по нему уже нельзя
    retired_secret_hash: Mapped[str | None] = mapped_column(String(64))
    claim_expires_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    claimed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    pop_hash: Mapped[str | None] = mapped_column(String(64))
    pop_seen_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )
    # Lab 12: курсор pull (ставит триггер, миграция 0005) и LWW имени
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.clock_timestamp())
    name_updated_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))

    tenant: Mapped[Tenant | None] = relationship(back_populates="devices")

    @property
    def topic_prefix(self) -> str:
        return f"tenants/{self.tenant.slug}/devices/{self.device_key}"


class AuditLog(Base):
    """Аудит claim/unclaim/reset. Без FK: запись должна пережить удаление
    устройства или пользователя — иначе спор о владении не расследовать."""
    __tablename__ = "audit_log"

    id: Mapped[int] = mapped_column(BigInteger, Identity(), primary_key=True)
    ts: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())
    action: Mapped[str] = mapped_column(String(32))
    ok: Mapped[bool] = mapped_column(Boolean)
    device_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    user_id: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    ip: Mapped[str | None] = mapped_column(String(64))
    detail: Mapped[dict] = mapped_column(JSONType, default=dict)


class Telemetry(Base):
    """Гипертаблица TimescaleDB. Ключ (device_id, metric, ts) даёт идемпотентность:
    дубликат QoS-пакета не создаёт вторую точку."""
    __tablename__ = "telemetry"
    __table_args__ = (
        Index("ix_telemetry_device_metric_ts", "device_id", "metric", "ts"),
    )

    device_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("devices.id", ondelete="CASCADE"), primary_key=True
    )
    metric: Mapped[str] = mapped_column(String(64), primary_key=True)
    ts: Mapped[datetime] = mapped_column(DateTime(timezone=True), primary_key=True)
    value: Mapped[float] = mapped_column(Float)
    unit: Mapped[str | None] = mapped_column(String(16))


class Command(Base):
    """command_id генерирует клиент — это и есть ключ идемпотентности
    при повторной отправке с флаки-сети."""
    __tablename__ = "commands"

    command_id: Mapped[uuid.UUID] = mapped_column(PgUUID(as_uuid=True), primary_key=True)
    device_id: Mapped[uuid.UUID] = mapped_column(
        ForeignKey("devices.id", ondelete="CASCADE"), index=True
    )
    issued_by: Mapped[uuid.UUID | None] = mapped_column(
        ForeignKey("users.id", ondelete="SET NULL")
    )
    type: Mapped[str] = mapped_column(String(32))
    params: Mapped[dict] = mapped_column(JSONType, default=dict)
    ttl_sec: Mapped[int] = mapped_column(default=60)
    status: Mapped[str] = mapped_column(String(16), default="pending", index=True)
    result: Mapped[dict | None] = mapped_column(JSONType)
    client_ts: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.now()
    )
    acked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # Lab 12: offline-очередь — когда нажали и до какого момента команда уместна
    queued_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    expires_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.clock_timestamp())


class PushToken(Base):
    """Токен FCM одной установки приложения. install_id — ключ: переустановка
    и новый токен заменяют запись, а не копят мёртвые токены."""
    __tablename__ = "push_tokens"

    install_id: Mapped[str] = mapped_column(String(64), primary_key=True)
    user_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("users.id", ondelete="CASCADE"),
                                               index=True)
    token: Mapped[str] = mapped_column(String(512))
    platform: Mapped[str] = mapped_column(String(16))
    app_version: Mapped[str | None] = mapped_column(String(32))
    transport: Mapped[str] = mapped_column(String(16), default="fcm")
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True),
                                                 server_default=func.now())


class Alert(Base):
    __tablename__ = "alerts"

    id: Mapped[int] = mapped_column(BigInteger, Identity(), primary_key=True)
    tenant_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("tenants.id", ondelete="CASCADE"))
    device_id: Mapped[uuid.UUID] = mapped_column(ForeignKey("devices.id", ondelete="CASCADE"))
    type: Mapped[str] = mapped_column(String(16))
    level: Mapped[str] = mapped_column(String(16))
    channel: Mapped[str] = mapped_column(String(32))
    title: Mapped[str] = mapped_column(String(160))
    body: Mapped[str] = mapped_column(String(400))
    metric: Mapped[str | None] = mapped_column(String(64))
    value: Mapped[float | None] = mapped_column(Float)
    dedup_key: Mapped[str] = mapped_column(String(160))
    notification_id: Mapped[int] = mapped_column()
    state: Mapped[str] = mapped_column(String(16), default="active")
    count: Mapped[int] = mapped_column(default=1)
    pushes: Mapped[int] = mapped_column(default=0)
    escalations: Mapped[int] = mapped_column(default=0)
    first_ts: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())
    last_ts: Mapped[datetime] = mapped_column(DateTime(timezone=True), server_default=func.now())
    resolved_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    acked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    acked_by: Mapped[uuid.UUID | None] = mapped_column(PgUUID(as_uuid=True))
    detail: Mapped[dict] = mapped_column(JSONType, default=dict)
    updated_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), server_default=func.clock_timestamp())

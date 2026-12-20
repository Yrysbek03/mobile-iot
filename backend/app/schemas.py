"""Схемы запросов/ответов. Валидация на границе, модели БД наружу не отдаём."""
import uuid
from datetime import datetime
from typing import Any

import email_validator
from pydantic import BaseModel, ConfigDict, EmailStr, Field

# Стенд живёт в домене .local (demo@miot.local) — это зарезервированный
# special-use TLD, который email_validator отклоняет по умолчанию.
email_validator.SPECIAL_USE_DOMAIN_NAMES = [
    d for d in email_validator.SPECIAL_USE_DOMAIN_NAMES if d != "local"
]


# ---------------------------- auth ----------------------------
class LoginRequest(BaseModel):
    email: EmailStr
    password: str = Field(min_length=8, max_length=128)


class RegisterRequest(BaseModel):
    email: EmailStr
    password: str = Field(min_length=8, max_length=128)


class RefreshRequest(BaseModel):
    refresh_token: str


class TokenPair(BaseModel):
    access_token: str
    refresh_token: str
    token_type: str = "bearer"
    expires_in: int


class UserOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    email: EmailStr
    role: str
    tenant_id: uuid.UUID


# --------------------------- devices --------------------------
class DeviceOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    id: uuid.UUID
    device_key: str
    name: str
    profile: str
    online: bool
    relay: bool
    last_seen: datetime | None
    config_desired: dict[str, Any] = {}
    config_reported: dict[str, Any] = {}
    # Lab 10
    model: str | None = None
    room: str | None = None
    claimed_at: datetime | None = None
    # Lab 12
    updated_at: datetime | None = None
    name_updated_at: datetime | None = None


class DeviceList(BaseModel):
    items: list[DeviceOut]
    total: int


class TelemetryPoint(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    metric: str
    value: float
    unit: str | None
    ts: datetime


class TelemetryList(BaseModel):
    items: list[TelemetryPoint]
    total: int


# -------------------------- commands --------------------------
class CommandRequest(BaseModel):
    command_id: uuid.UUID = Field(default_factory=uuid.uuid4)
    type: str = Field(pattern="^(relay|reboot|identify)$")
    params: dict[str, Any] = {}
    ttl_sec: int = Field(default=60, ge=1, le=3600)
    # client_ts — момент ОТПРАВКИ (проверка свежести ±5 мин, Lab 11);
    # created_at/expires_at — когда нажали и до какого момента команда уместна (Lab 12)
    client_ts: datetime | None = None
    created_at: datetime | None = None
    expires_at: datetime | None = None


class CommandOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    command_id: uuid.UUID
    device_id: uuid.UUID
    type: str
    params: dict[str, Any] = {}
    status: str
    result: dict[str, Any] | None = None
    ttl_sec: int
    created_at: datetime
    acked_at: datetime | None = None
    queued_at: datetime | None = None
    expires_at: datetime | None = None
    updated_at: datetime | None = None


class ConfigRequest(BaseModel):
    """desired-часть digital twin. version монотонно растёт."""
    telemetry_interval: int | None = Field(default=None, ge=1, le=3600)
    threshold_high: float | None = None


class ConfigOut(BaseModel):
    desired: dict[str, Any]
    reported: dict[str, Any]


# ------------------------- analytics (Lab 9) -------------------------
class SeriesStats(BaseModel):
    min: float | None
    max: float | None
    avg: float | None
    p95: float | None
    # raw — точный перцентиль по сырым; bucket_avg — приближение по средним бакетов
    p95_basis: str
    count: int
    expected: int
    missing_ratio: float


class SeriesOut(BaseModel):
    model_config = ConfigDict(populate_by_name=True)

    device_id: str
    metric: str
    unit: str | None
    from_: datetime = Field(serialization_alias="from", validation_alias="from")
    to: datetime
    requested_bucket: str
    bucket: str                 # фактически выбранный: raw | 1m | 15m | 1h | 1d
    bucket_sec: int
    source: str                 # таблица или continuous aggregate
    interval_sec: float
    max_points: int
    rows_read: int
    downsampled: bool
    db_ms: float
    columns: list[str]
    points: list[list[float]]
    stats: SeriesStats
    plan: list[str] | None = None


# ----------------------- provisioning (Lab 10) -----------------------
class ManufactureRequest(BaseModel):
    model: str = Field(default="ENV-1", pattern=r"^[A-Za-z0-9_.-]{1,24}$")
    ttl_minutes: int = Field(default=60 * 24 * 30, ge=0, le=60 * 24 * 365)
    name: str | None = Field(default=None, max_length=128)


class ManufactureOut(BaseModel):
    device_id: uuid.UUID
    model: str
    claim_secret: str           # показывается один раз — в БД только хеш
    claim_expires_at: datetime
    qr_payload: str


class ClaimRequest(BaseModel):
    device_id: uuid.UUID
    claim_secret: str = Field(min_length=8, max_length=128)
    # одноразовый токен, который приложение передало устройству по BLE
    pop: str = Field(min_length=16, max_length=64, pattern=r"^[0-9a-f]+$")
    name: str | None = Field(default=None, min_length=2, max_length=40)
    room: str | None = Field(default=None, max_length=40)


class ClaimedDevice(DeviceOut):
    pass


class UnclaimOut(BaseModel):
    device_id: uuid.UUID
    # код передачи новому владельцу: новый claim_secret с коротким TTL
    transfer_qr: str
    transfer_expires_at: datetime
    factory_reset_hint: str


class ConfigPatch(BaseModel):
    """PATCH конфигурации. name — атрибут в облаке; остальное уходит устройству
    как desired и считается применённым только после reported."""
    name: str | None = Field(default=None, min_length=2, max_length=40)
    room: str | None = Field(default=None, max_length=40)
    telemetry_interval: int | None = Field(default=None, ge=1, le=3600)
    threshold_low: float | None = None
    threshold_high: float | None = None
    clear: list[str] = []       # какие пороги сбросить: ["threshold_low", ...]
    # Lab 12: правка из offline-очереди. base_version/base — что видел пользователь
    # (конфликт по полям → 409), name_changed_at — время правки имени (LWW)
    base_version: int | None = Field(default=None, ge=0)
    base: dict[str, Any] | None = None
    name_changed_at: datetime | None = None


class ConfigState(BaseModel):
    name: str
    room: str | None
    online: bool
    desired: dict[str, Any]
    reported: dict[str, Any]
    # synced | applying | rejected | queued | timeout
    sync: str
    reason: str | None = None
    desired_at: datetime | None = None
    name_updated_at: datetime | None = None


class AuditEntry(BaseModel):
    model_config = ConfigDict(from_attributes=True)

    ts: datetime
    action: str
    ok: bool
    device_id: uuid.UUID | None
    user_id: uuid.UUID | None
    ip: str | None
    detail: dict[str, Any] = {}

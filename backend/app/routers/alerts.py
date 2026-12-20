"""Lab 11: push-токены, история алертов с подтверждением, настройки уведомлений,
события безопасности от клиента (pin_mismatch)."""
import re
import uuid
from datetime import datetime, timezone
from typing import Annotated, Any, Literal

from fastapi import APIRouter, HTTPException, Query, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field, field_validator
from sqlalchemy import delete, select
from sqlalchemy.dialects.postgresql import insert as pg_insert

from app.deps import CurrentUser, SessionDep
from app.models import Alert, Device, PushToken
from app.provisioning import audit

router = APIRouter(prefix="/api/v1", tags=["alerts"])
UTC = timezone.utc

CHANNELS = ("info", "device_status", "threshold_warning", "critical_alert")
_HHMM = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")


# ------------------------------------------------------------------ схемы
class PushRegister(BaseModel):
    install_id: str = Field(min_length=8, max_length=64, pattern=r"^[A-Za-z0-9_-]+$")
    token: str = Field(min_length=10, max_length=512)
    platform: Literal["android", "ios"]
    app_version: str | None = Field(default=None, max_length=32)
    transport: Literal["fcm"] = "fcm"


class AlertOut(BaseModel):
    model_config = ConfigDict(from_attributes=True)
    id: int
    type: str
    level: str
    channel: str
    title: str
    body: str
    metric: str | None
    value: float | None
    dedup_key: str
    notification_id: int
    state: str
    count: int
    escalations: int
    first_ts: datetime
    last_ts: datetime
    resolved_at: datetime | None
    acked_at: datetime | None
    device_key: str = ""


class QuietHours(BaseModel):
    start: str
    end: str
    tz_offset_min: int = Field(default=0, ge=-720, le=840)

    @field_validator("start", "end")
    @classmethod
    def _hhmm(cls, v: str) -> str:
        if not _HHMM.match(v):
            raise ValueError("формат HH:MM")
        return v


class NotificationPrefs(BaseModel):
    # критичные выключить нельзя — валидатор вырезает их
    disabled: list[Literal["info", "device_status", "threshold_warning"]] = []
    quiet: QuietHours | None = None


class SecurityEvent(BaseModel):
    type: Literal["pin_mismatch", "root_detected", "tls_error"]
    host: str = Field(max_length=255)
    detail: dict[str, Any] = {}


# ------------------------------------------------------------------ push
@router.post("/push/register", status_code=204, summary="Регистрация FCM-токена установки")
async def register_token(body: PushRegister, user: CurrentUser, session: SessionDep) -> Response:
    # Тот же токен у другой установки/пользователя — устаревшая запись
    await session.execute(delete(PushToken).where(PushToken.token == body.token,
                                                  PushToken.install_id != body.install_id))
    # Атомарный upsert: приложение шлёт регистрацию из getToken и onTokenRefresh
    # почти одновременно — «прочитать, потом вставить» давало 500 (дубль ключа).
    values = dict(install_id=body.install_id, user_id=user.id, token=body.token,
                  platform=body.platform, app_version=body.app_version,
                  transport=body.transport, updated_at=datetime.now(UTC))
    stmt = pg_insert(PushToken).values(**values)
    await session.execute(stmt.on_conflict_do_update(
        index_elements=[PushToken.install_id],
        set_={k: stmt.excluded[k] for k in values if k != "install_id"}))
    await session.commit()
    return Response(status_code=204)


@router.delete("/push/register/{install_id}", status_code=204,
               summary="Logout: токен этой установки больше не получает push")
async def unregister_token(install_id: str, user: CurrentUser, session: SessionDep) -> Response:
    await session.execute(delete(PushToken).where(PushToken.install_id == install_id,
                                                  PushToken.user_id == user.id))
    await session.commit()
    return Response(status_code=204)


# ------------------------------------------------------------------ алерты
@router.get("/alerts", response_model=list[AlertOut], summary="История событий арендатора")
async def list_alerts(
    user: CurrentUser, session: SessionDep,
    level: Annotated[Literal["info", "warning", "critical"] | None, Query()] = None,
    state: Annotated[Literal["active", "resolved"] | None, Query()] = None,
    limit: Annotated[int, Query(ge=1, le=200)] = 100,
) -> list[AlertOut]:
    q = (select(Alert, Device.device_key).join(Device, Device.id == Alert.device_id)
         .where(Alert.tenant_id == user.tenant_id))
    if level:
        q = q.where(Alert.level == level)
    if state:
        q = q.where(Alert.state == state)
    rows = (await session.execute(q.order_by(Alert.last_ts.desc()).limit(limit))).all()
    return [AlertOut.model_validate(a).model_copy(update={"device_key": key}) for a, key in rows]


@router.post("/alerts/{alert_id}/ack", response_model=AlertOut, summary="Подтвердить событие")
async def ack_alert(alert_id: int, user: CurrentUser, session: SessionDep) -> AlertOut:
    # BOLA: чужой алерт неотличим от несуществующего
    row = (await session.execute(
        select(Alert, Device.device_key).join(Device, Device.id == Alert.device_id)
        .where(Alert.id == alert_id, Alert.tenant_id == user.tenant_id))).one_or_none()
    if row is None:
        raise HTTPException(status_code=404, detail="Alert not found")
    alert, key = row
    if alert.acked_at is None:
        alert.acked_at, alert.acked_by = datetime.now(UTC), user.id
        await session.commit()
    return AlertOut.model_validate(alert).model_copy(update={"device_key": key})


# ------------------------------------------------------------------ настройки
@router.get("/notifications/prefs", response_model=NotificationPrefs)
async def get_prefs(user: CurrentUser) -> NotificationPrefs:
    return NotificationPrefs.model_validate(user.notification_prefs or {})


@router.put("/notifications/prefs", response_model=NotificationPrefs)
async def put_prefs(body: NotificationPrefs, user: CurrentUser,
                    session: SessionDep) -> NotificationPrefs:
    user.notification_prefs = body.model_dump()
    session.add(user)
    await session.commit()
    return body


# ------------------------------------------------------------------ безопасность
@router.post("/security/events", status_code=status.HTTP_202_ACCEPTED,
             summary="Событие безопасности от клиента (pin_mismatch и др.)")
async def security_event(body: SecurityEvent, user: CurrentUser, session: SessionDep,
                         request: Request) -> dict:
    audit(session, body.type, False, user_id=user.id, request=request, host=body.host,
          **{k: str(v)[:200] for k, v in list(body.detail.items())[:10]})
    await session.commit()
    return {"status": "recorded", "id": str(uuid.uuid4())}

"""Lab 12: pull для offline-клиента — всё, что изменилось после курсора.

GET /api/v1/sync?cursor=<opaque>&limit=N → {devices, commands, alerts, cursor, has_more}.
Keyset по (updated_at, pk) отдельно для каждой сущности; всё — в границах
тенанта текущего пользователя (BOLA). Подробности — docs/architecture/offline-sync.md.
"""
from datetime import datetime, timedelta, timezone
from typing import Annotated

from fastapi import APIRouter, Query
from pydantic import BaseModel
from sqlalchemy import String, cast, select, tuple_

from app.deps import CurrentUser, SessionDep
from app.models import Alert, Command, Device
from app.provisioning import fail
from app.routers.alerts import AlertOut
from app.schemas import CommandOut, DeviceOut
from app.sync import BadCursor, advance, decode_cursor, encode_cursor

router = APIRouter(prefix="/api/v1", tags=["sync"])
UTC = timezone.utc

# Транзакция, начатая раньше, но закоммиченная позже, получает updated_at меньше
# уже выданного курсора — такие строки потерялись бы. Свежее 1 с не отдаём.
SETTLE = timedelta(seconds=1)


class SyncCommand(CommandOut):
    device_key: str = ""


class SyncAlert(AlertOut):
    updated_at: datetime | None = None


class SyncOut(BaseModel):
    devices: list[DeviceOut]
    commands: list[SyncCommand]
    alerts: list[SyncAlert]
    cursor: str
    has_more: bool
    full: bool                 # курсора не было: devices — полный список тенанта
    server_time: datetime


def _after(col_ts, col_id, pos):
    """(updated_at, id) > (ts, id) — id сравниваем строкой, как он лежит в курсоре."""
    if pos is None:
        return None
    return tuple_(col_ts, cast(col_id, String)) > tuple_(pos[0], pos[1])


@router.get("/sync", response_model=SyncOut, summary="Изменения после курсора (offline-sync)")
async def sync(
    user: CurrentUser,
    session: SessionDep,
    cursor: Annotated[str | None, Query(max_length=1024)] = None,
    limit: Annotated[int, Query(ge=1, le=500)] = 200,
) -> SyncOut:
    try:
        pos = decode_cursor(cursor)
    except BadCursor:
        raise fail(422, "bad_cursor", "Курсор не распознан — выполните полную синхронизацию.") from None

    now = datetime.now(UTC)
    upto = now - SETTLE
    out: dict[str, list] = {}

    # ---- devices (без невостребованных: их тенант уже не видит)
    q = select(Device).where(Device.tenant_id == user.tenant_id, Device.state != "unclaimed",
                             Device.updated_at <= upto)
    cond = _after(Device.updated_at, Device.id, pos.get("devices"))
    if cond is not None:
        q = q.where(cond)
    devices = (await session.execute(
        q.order_by(Device.updated_at, cast(Device.id, String)).limit(limit))).scalars().all()

    # ---- commands устройств тенанта
    q = (select(Command, Device.device_key).join(Device, Device.id == Command.device_id)
         .where(Device.tenant_id == user.tenant_id, Command.updated_at <= upto))
    cond = _after(Command.updated_at, Command.command_id, pos.get("commands"))
    if cond is not None:
        q = q.where(cond)
    commands = (await session.execute(
        q.order_by(Command.updated_at, cast(Command.command_id, String)).limit(limit))).all()

    # ---- alerts тенанта
    q = (select(Alert, Device.device_key).join(Device, Device.id == Alert.device_id)
         .where(Alert.tenant_id == user.tenant_id, Alert.updated_at <= upto))
    cond = _after(Alert.updated_at, Alert.id, pos.get("alerts"))
    if cond is not None:
        q = q.where(cond)
    alerts = (await session.execute(
        q.order_by(Alert.updated_at, cast(Alert.id, String)).limit(limit))).all()

    new = advance(pos, "devices", [(d.updated_at, str(d.id)) for d in devices])
    new = advance(new, "commands", [(c.updated_at, str(c.command_id)) for c, _ in commands])
    new = advance(new, "alerts", [(a.updated_at, str(a.id)) for a, _ in alerts])
    out_cursor = encode_cursor(new)

    return SyncOut(
        devices=[DeviceOut.model_validate(d) for d in devices],
        commands=[SyncCommand.model_validate(c).model_copy(update={"device_key": k})
                  for c, k in commands],
        alerts=[SyncAlert.model_validate(a).model_copy(update={"device_key": k})
                for a, k in alerts],
        cursor=out_cursor,
        has_more=max(len(devices), len(commands), len(alerts)) >= limit,
        full=not cursor,
        server_time=now,
    )

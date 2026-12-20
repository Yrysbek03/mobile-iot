"""Устройства: список, телеметрия, команды, конфигурация (digital twin)."""
import uuid
from datetime import datetime, timedelta, timezone
from typing import Annotated

from fastapi import APIRouter, HTTPException, Query, Request, status
from sqlalchemy import func, select

from app import cache
from app.deps import CurrentUser, DeviceDep, SessionDep
from app.models import Command, Device, Telemetry
from app.config import settings
from app.mqtt import bridge
from app.provisioning import audit, fail, hit
from app.sync import command_ttl_left
from app.schemas import (
    CommandOut, CommandRequest, DeviceList, DeviceOut,
    TelemetryList, TelemetryPoint,
)

router = APIRouter(prefix="/api/v1/devices", tags=["devices"])
UTC = timezone.utc

MAX_POINTS = 10_000


@router.get("", response_model=DeviceList, summary="Список устройств арендатора")
async def list_devices(
    user: CurrentUser,
    session: SessionDep,
    online: Annotated[bool | None, Query(description="Фильтр по доступности")] = None,
    limit: Annotated[int, Query(ge=1, le=500)] = 100,
    offset: Annotated[int, Query(ge=0)] = 0,
) -> DeviceList:
    base = select(Device).where(Device.tenant_id == user.tenant_id,
                                Device.state != "unclaimed")
    if online is not None:
        base = base.where(Device.online.is_(online))

    total = (await session.execute(
        select(func.count()).select_from(base.subquery())
    )).scalar_one()
    rows = (await session.execute(
        base.order_by(Device.device_key).limit(limit).offset(offset)
    )).scalars().all()
    return DeviceList(items=[DeviceOut.model_validate(d) for d in rows], total=total)


@router.get("/{device_id}", response_model=DeviceOut, summary="Карточка устройства")
async def get_device_detail(device: DeviceDep) -> Device:
    return device


@router.get("/{device_id}/state", summary="Последнее состояние (кэш Redis)")
async def get_device_state(device: DeviceDep) -> dict:
    cached = await cache.get_state(str(device.id))
    if cached:
        return {"source": "cache", **cached}
    return {
        "source": "db",
        "online": device.online,
        "relay": device.relay,
        "ts": device.last_seen.isoformat() if device.last_seen else None,
    }


@router.get("/{device_id}/telemetry", response_model=TelemetryList,
            summary="История телеметрии")
async def get_telemetry(
    device: DeviceDep,
    session: SessionDep,
    metric: Annotated[str | None, Query(description="Имя метрики")] = None,
    from_: Annotated[datetime | None, Query(alias="from")] = None,
    to: Annotated[datetime | None, Query()] = None,
    limit: Annotated[int, Query(ge=1, le=MAX_POINTS)] = 1000,
) -> TelemetryList:
    # Окно по умолчанию — час: запрос без границ не должен поднимать всю гипертаблицу.
    start = from_ or datetime.now(UTC) - timedelta(hours=1)
    end = to or datetime.now(UTC)
    if start.tzinfo is None:
        start = start.replace(tzinfo=UTC)
    if end.tzinfo is None:
        end = end.replace(tzinfo=UTC)
    if start >= end:
        raise HTTPException(status_code=422, detail="'from' must be earlier than 'to'")

    base = select(Telemetry).where(
        Telemetry.device_id == device.id, Telemetry.ts >= start, Telemetry.ts <= end
    )
    if metric:
        base = base.where(Telemetry.metric == metric)

    rows = (await session.execute(
        base.order_by(Telemetry.ts.desc()).limit(limit)
    )).scalars().all()
    points = [TelemetryPoint.model_validate(r) for r in reversed(rows)]
    return TelemetryList(items=points, total=len(points))


@router.post("/{device_id}/commands", response_model=CommandOut,
             status_code=status.HTTP_202_ACCEPTED, summary="Отправить команду устройству")
async def send_command(
    body: CommandRequest,
    device: DeviceDep,
    session: SessionDep,
    user: CurrentUser,
    request: Request,
) -> Command:
    # Lab 11, п. 22. Свежесть: команда, «записанная» и переигранная позже, отклоняется.
    now = datetime.now(UTC)
    if body.client_ts is not None:
        ts = body.client_ts if body.client_ts.tzinfo else body.client_ts.replace(tzinfo=UTC)
        if abs((now - ts).total_seconds()) > settings.command_clock_skew_sec:
            audit(session, "command_stale", False, device_id=device.id, user_id=user.id,
                  request=request, command_id=str(body.command_id), client_ts=ts.isoformat())
            await session.commit()
            raise fail(422, "stale_command",
                       "Время команды отличается от серверного больше чем на 5 минут.")

    # Идемпотентность: клиент с плохой сетью повторяет POST с тем же command_id,
    # и получает ту же команду, а не вторую. Тот же id с ДРУГИМ содержимым — replay.
    existing = (await session.execute(
        select(Command).where(Command.command_id == body.command_id)
    )).scalar_one_or_none()
    if existing is not None:
        if existing.device_id != device.id or existing.type != body.type \
                or (existing.params or {}) != body.params:
            audit(session, "command_replay", False, device_id=device.id, user_id=user.id,
                  request=request, command_id=str(body.command_id))
            await session.commit()
            raise fail(409, "command_replay", "command_id уже использован для другой команды.")
        return existing

    # Lab 12: команда из offline-очереди со сроком жизни. Проверка ПОСЛЕ
    # идемпотентности: повтор уже принятой команды (ответ потерялся) — не 410.
    ttl = command_ttl_left(body.expires_at, now, body.ttl_sec)
    if ttl is None:
        audit(session, "command_expired", False, device_id=device.id, user_id=user.id,
              request=request, command_id=str(body.command_id),
              expires_at=body.expires_at.isoformat() if body.expires_at else None)
        await session.commit()
        raise fail(410, "expired", "Срок команды истёк — она не была отправлена устройству.")
    if body.expires_at is not None and body.expires_at.tzinfo is None:
        body.expires_at = body.expires_at.replace(tzinfo=UTC)

    ok, retry = await hit(f"cmd:{device.id}", settings.command_rate_per_min, 60)
    if not ok:
        audit(session, "command_rate_limited", False, device_id=device.id, user_id=user.id,
              request=request)
        await session.commit()
        raise fail(429, "rate_limited", "Слишком много команд устройству. Подождите.",
                   headers={"Retry-After": str(retry)})

    command = Command(
        command_id=body.command_id,
        device_id=device.id,
        issued_by=user.id,
        type=body.type,
        params=body.params,
        ttl_sec=ttl,
        client_ts=body.client_ts,
        queued_at=body.created_at,
        expires_at=body.expires_at,
        status="pending",
    )
    session.add(command)
    await session.commit()
    await session.refresh(command)

    # ts — момент публикации: устройство само отбракует команду по TTL.
    await bridge.publish(f"{device.topic_prefix}/commands/req", {
        "command_id": str(command.command_id),
        "type": command.type,
        "params": command.params,
        "ttl_sec": command.ttl_sec,
        "ts": datetime.now(UTC).isoformat().replace("+00:00", "Z"),
    }, qos=1)
    return command


@router.get("/{device_id}/commands", response_model=list[CommandOut],
            summary="История команд устройства")
async def list_commands(
    device: DeviceDep,
    session: SessionDep,
    limit: Annotated[int, Query(ge=1, le=200)] = 50,
) -> list[Command]:
    rows = (await session.execute(
        select(Command)
        .where(Command.device_id == device.id)
        .order_by(Command.created_at.desc())
        .limit(limit)
    )).scalars().all()
    return list(rows)


@router.get("/{device_id}/commands/{command_id}", response_model=CommandOut,
            summary="Статус конкретной команды")
async def get_command(
    command_id: uuid.UUID,
    device: DeviceDep,
    session: SessionDep,
) -> Command:
    command = (await session.execute(
        select(Command).where(
            Command.command_id == command_id, Command.device_id == device.id
        )
    )).scalar_one_or_none()
    if command is None:
        raise HTTPException(status_code=404, detail="Command not found")
    return command

# Конфигурация (digital twin) — app/routers/provisioning.py (Lab 10).

"""Зависимости FastAPI: сессия, текущий пользователь, устройство в границах арендатора."""
import uuid
from typing import Annotated

import jwt
from fastapi import Depends, HTTPException, Path, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import selectinload

from app.db import get_session
from app.models import Device, User
from app.security import ACCESS, decode_token

# auto_error=False — хотим отдавать 401, а не 403, когда заголовка нет вовсе.
bearer = HTTPBearer(auto_error=False)

SessionDep = Annotated[AsyncSession, Depends(get_session)]

_UNAUTHORIZED = HTTPException(
    status_code=status.HTTP_401_UNAUTHORIZED,
    detail="Not authenticated",
    headers={"WWW-Authenticate": "Bearer"},
)


async def get_current_user(
    session: SessionDep,
    creds: Annotated[HTTPAuthorizationCredentials | None, Depends(bearer)],
) -> User:
    if creds is None or not creds.credentials:
        raise _UNAUTHORIZED
    try:
        claims = decode_token(creds.credentials, ACCESS)
        user_id = uuid.UUID(claims["sub"])
    except (jwt.PyJWTError, KeyError, ValueError):
        raise _UNAUTHORIZED from None

    user = (await session.execute(
        select(User).where(User.id == user_id, User.is_active.is_(True))
    )).scalar_one_or_none()
    if user is None:
        raise _UNAUTHORIZED
    return user


CurrentUser = Annotated[User, Depends(get_current_user)]


async def get_device(
    session: SessionDep,
    user: CurrentUser,
    device_id: Annotated[str, Path(description="UUID устройства или его device_key")],
) -> Device:
    """Защита от BOLA: выборка всегда ограничена tenant_id текущего пользователя,
    чужое устройство неотличимо от несуществующего — одинаковый 404."""
    query = select(Device).options(selectinload(Device.tenant)).where(
        Device.tenant_id == user.tenant_id
    )
    try:
        query = query.where(Device.id == uuid.UUID(device_id))
    except ValueError:
        query = query.where(Device.device_key == device_id)

    device = (await session.execute(query)).scalar_one_or_none()
    if device is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Device not found")
    return device


DeviceDep = Annotated[Device, Depends(get_device)]

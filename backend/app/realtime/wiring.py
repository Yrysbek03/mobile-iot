"""Привязка ws_hub к этому backend'у (Lab 7).

* токен: тот же access JWT, что и для REST (app.security.decode_token);
* «свои» устройства = устройства арендатора пользователя (tenant из токена);
  id в WS — device_key (dev-000), как в MQTT-топиках и в мобильном клиенте.
"""
import uuid

from sqlalchemy import select

from app.db import SessionLocal
from app.models import Device
from app.realtime import ws_hub
from app.security import ACCESS, decode_token


async def _principal(token: str) -> str | None:
    """token -> tenant_id (строка) или None. Пользователь/тип проверяет decode_token."""
    try:
        claims = decode_token(token, ACCESS)
        return str(uuid.UUID(claims["tenant"]))
    except Exception:  # noqa: BLE001 — любой невалидный токен = отказ
        return None


async def _device_keys(tenant_id: str) -> set[str]:
    async with SessionLocal() as s:
        rows = await s.execute(
            select(Device.device_key).where(Device.tenant_id == uuid.UUID(tenant_id))
        )
        return {r[0] for r in rows}


def setup() -> None:
    ws_hub.configure(decoder=_principal, lookup=_device_keys)

"""Демо-данные учебного стенда. Идемпотентно: повторный запуск ничего не ломает."""
import logging

from sqlalchemy import select

from app.config import settings
from app.db import SessionLocal
from app.models import Tenant, User
from app.security import hash_password

log = logging.getLogger("miot.seed")


async def seed_demo_user() -> None:
    await _seed(settings.demo_tenant, settings.demo_email, settings.demo_password)
    await _seed(settings.other_tenant, settings.other_email, settings.other_password)


async def _seed(slug: str, email: str, password: str) -> None:
    async with SessionLocal() as s:
        tenant = (await s.execute(
            select(Tenant).where(Tenant.slug == slug)
        )).scalar_one_or_none()
        if tenant is None:
            tenant = Tenant(slug=slug, name=f"Demo tenant {slug}")
            s.add(tenant)
            await s.flush()

        email = email.lower()
        user = (await s.execute(select(User).where(User.email == email))).scalar_one_or_none()
        if user is None:
            s.add(User(
                tenant_id=tenant.id,
                email=email,
                password_hash=hash_password(password),
                role="admin",
            ))
            log.info("seeded demo user %s (tenant %s)", email, tenant.slug)
        await s.commit()

"""Пароли (bcrypt) и JWT-токены доступа/обновления."""
import uuid
from datetime import datetime, timedelta, timezone

import bcrypt
import jwt

from app.config import settings

UTC = timezone.utc

ACCESS = "access"
REFRESH = "refresh"


def hash_password(password: str) -> str:
    return bcrypt.hashpw(password.encode(), bcrypt.gensalt()).decode()


def verify_password(password: str, password_hash: str) -> bool:
    try:
        return bcrypt.checkpw(password.encode(), password_hash.encode())
    except ValueError:
        return False


def _token(sub: str, tenant: str, kind: str, ttl: timedelta,
           extra: dict | None = None) -> str:
    now = datetime.now(UTC)
    payload = {
        "sub": sub,
        "tenant": tenant,
        "typ": kind,
        "iat": int(now.timestamp()),
        "exp": int((now + ttl).timestamp()),
        "jti": uuid.uuid4().hex,
        **(extra or {}),
    }
    return jwt.encode(payload, settings.jwt_secret, algorithm=settings.jwt_algorithm)


def create_access_token(user_id: uuid.UUID, tenant_id: uuid.UUID) -> str:
    return _token(str(user_id), str(tenant_id), ACCESS,
                  timedelta(minutes=settings.access_ttl_minutes))


def create_refresh_token(user_id: uuid.UUID, tenant_id: uuid.UUID,
                         family: str | None = None) -> str:
    """family — id «семьи» токенов одной сессии входа (Lab 5, ротация)."""
    return _token(str(user_id), str(tenant_id), REFRESH,
                  timedelta(days=settings.refresh_ttl_days),
                  {"fam": family} if family else None)


def decode_token(token: str, expected_type: str) -> dict:
    """Бросает jwt.PyJWTError при любой проблеме — подпись, срок, тип."""
    claims = jwt.decode(token, settings.jwt_secret, algorithms=[settings.jwt_algorithm])
    if claims.get("typ") != expected_type:
        raise jwt.InvalidTokenError(f"expected {expected_type} token")
    return claims

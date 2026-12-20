"""Final: регистрация (чек-лист практики 15, п. 6) и лимит попыток входа (threat model T-03)."""
import asyncio

import pytest
from fastapi import HTTPException
from pydantic import ValidationError

from app.routers import auth
from app.schemas import RegisterRequest


def test_register_request_validates_email_and_password_length():
    RegisterRequest(email="new@miot.local", password="12345678")
    with pytest.raises(ValidationError):
        RegisterRequest(email="not-an-email", password="12345678")
    with pytest.raises(ValidationError):
        RegisterRequest(email="new@miot.local", password="short")


def test_registration_can_be_disabled(monkeypatch):
    monkeypatch.setattr(auth.settings, "allow_registration", False)
    with pytest.raises(HTTPException) as e:
        asyncio.run(auth.register(RegisterRequest(email="x@miot.local", password="12345678"),
                                  session=None, request=None))
    assert e.value.status_code == 403 and e.value.detail["code"] == "registration_disabled"


def test_login_is_rate_limited_before_password_check(monkeypatch):
    async def deny(key, limit, window):
        assert key == "login:demo@miot.local" and window == 900
        return False, 123

    monkeypatch.setattr(auth, "hit", deny)
    with pytest.raises(HTTPException) as e:   # session=None: до БД дело не доходит
        asyncio.run(auth.login(auth.LoginRequest(email="Demo@miot.local", password="12345678"),
                               session=None))
    assert e.value.status_code == 429 and e.value.headers["Retry-After"] == "123"

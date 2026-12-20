"""Аутентификация: пара токенов, обновление, профиль."""
import logging
import uuid

import jwt
from fastapi import APIRouter, HTTPException, Request, Response, status
from sqlalchemy import select

from app.config import settings
from app.deps import CurrentUser, SessionDep
from app.models import Tenant, User
from app.provisioning import client_ip, fail, hit
from app.schemas import LoginRequest, RefreshRequest, RegisterRequest, TokenPair, UserOut
from app.refresh_store import store as refresh_store
from app.security import (
    REFRESH, create_access_token, create_refresh_token, decode_token, hash_password,
    verify_password,
)

log = logging.getLogger("auth")

router = APIRouter(prefix="/api/v1/auth", tags=["auth"])

_BAD_CREDENTIALS = HTTPException(
    status_code=status.HTTP_401_UNAUTHORIZED,
    detail="Invalid email or password",
)


_INVALID_REFRESH = HTTPException(
    status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid refresh token"
)


def _pair(user: User, family: str) -> tuple[TokenPair, str]:
    """Новая пара токенов; refresh принадлежит семье family. Возвращает и его jti."""
    refresh_token = create_refresh_token(user.id, user.tenant_id, family)
    jti = decode_token(refresh_token, REFRESH)["jti"]
    return TokenPair(
        access_token=create_access_token(user.id, user.tenant_id),
        refresh_token=refresh_token,
        expires_in=settings.access_ttl_minutes * 60,
    ), jti


@router.post("/register", response_model=UserOut, status_code=status.HTTP_201_CREATED,
             summary="Регистрация: новый пользователь получает своего арендатора",
             responses={403: {"description": "registration_disabled"},
                        409: {"description": "email_taken"},
                        429: {"description": "rate_limited"}})
async def register(body: RegisterRequest, session: SessionDep, request: Request) -> User:
    if not settings.allow_registration:
        raise fail(403, "registration_disabled", "Регистрация отключена — обратитесь к администратору.")
    ok, retry = await hit(f"register:{client_ip(request)}", settings.register_per_hour_per_ip, 3600)
    if not ok:
        raise fail(429, "rate_limited", "Слишком много регистраций. Подождите.",
                   headers={"Retry-After": str(retry)})
    email = body.email.lower()
    if (await session.execute(select(User.id).where(User.email == email))).first():
        # Раскрывает факт существования учётки — плата за понятную ошибку; перебор
        # ограничен лимитом выше (принятый риск, threat model).
        raise fail(409, "email_taken", "Пользователь с таким email уже есть.")
    # Свой арендатор: устройства нового пользователя изолированы от всех остальных.
    tenant = Tenant(slug=f"u-{uuid.uuid4().hex[:10]}", name=email)
    session.add(tenant)
    await session.flush()
    user = User(tenant_id=tenant.id, email=email, password_hash=hash_password(body.password),
                role="admin")   # владелец своего арендатора, как demo-учётки
    session.add(user)
    await session.commit()
    await session.refresh(user)
    log.info("registered %s (tenant %s)", email, tenant.slug)
    return user


@router.post("/login", response_model=TokenPair, summary="Вход по email и паролю",
             responses={429: {"description": "rate_limited"}})
async def login(body: LoginRequest, session: SessionDep) -> TokenPair:
    ok, retry = await hit(f"login:{body.email.lower()}", settings.login_attempts_per_15min, 900)
    if not ok:
        raise fail(429, "rate_limited", "Слишком много попыток входа. Подождите.",
                   headers={"Retry-After": str(retry)})
    user = (await session.execute(
        select(User).where(User.email == body.email.lower(), User.is_active.is_(True))
    )).scalar_one_or_none()
    # Одинаковый ответ на «нет пользователя» и «неверный пароль»:
    # иначе эндпоинт превращается в перечислитель учётных записей.
    if user is None or not verify_password(body.password, user.password_hash):
        raise _BAD_CREDENTIALS
    family = uuid.uuid4().hex  # новая сессия входа = новая семья refresh-токенов
    pair, jti = _pair(user, family)
    await refresh_store.start(family, jti, str(user.id))
    return pair


@router.post("/refresh", response_model=TokenPair, summary="Обновление пары токенов")
async def refresh(body: RefreshRequest, session: SessionDep) -> TokenPair:
    """Ротация: каждый refresh одноразовый. Повторное предъявление уже
    использованного refresh = утечка -> отзываем всю семью (сессию)."""
    try:
        claims = decode_token(body.refresh_token, REFRESH)
        user_id = uuid.UUID(claims["sub"])
        family, old_jti = claims["fam"], claims["jti"]
    except (jwt.PyJWTError, KeyError, ValueError):
        # в т.ч. токены, выданные до включения ротации (без fam) — нужен новый вход
        raise _INVALID_REFRESH from None

    user = (await session.execute(
        select(User).where(User.id == user_id, User.is_active.is_(True))
    )).scalar_one_or_none()
    if user is None:
        raise _INVALID_REFRESH

    pair, new_jti = _pair(user, family)
    result = await refresh_store.rotate(family, old_jti, new_jti)
    if result == "reuse":
        log.warning("refresh token reuse detected: user=%s family=%s — session revoked",
                    user_id, family)
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Refresh token reuse detected, session revoked",
        )
    if result == "revoked":
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED, detail="Session revoked"
        )
    return pair


@router.post("/logout", status_code=204, summary="Выход: отзыв refresh-токена этой сессии")
async def logout(body: RefreshRequest) -> Response:
    """Lab 11 (найдено при проверке logout): эндпоинта не было — клиент получал
    404, а refresh-токен оставался действующим 30 дней. Access-токен живёт
    ещё до 15 минут — это принятый остаточный риск (короткий TTL)."""
    try:
        claims = decode_token(body.refresh_token, REFRESH)
        await refresh_store.revoke(claims["fam"])
    except (jwt.PyJWTError, KeyError):
        pass   # невалидный токен — отзывать нечего; ответ одинаковый
    return Response(status_code=204)


@router.post("/logout-all", status_code=204, summary="Выйти на всех устройствах")
async def logout_all(user: CurrentUser) -> Response:
    n = await refresh_store.revoke_user(str(user.id))
    log.info("logout-all user=%s: отозвано сессий %d", user.id, n)
    return Response(status_code=204)


@router.get("/me", response_model=UserOut, summary="Текущий пользователь")
async def me(user: CurrentUser) -> User:
    return user

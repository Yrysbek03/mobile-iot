"""Lab 11: доставка push через Firebase Cloud Messaging (HTTP v1 через firebase-admin).

Ключ сервисного аккаунта — только из окружения/секрета (FCM_CREDENTIALS=путь),
в репозиторий не попадает. Без ключа отправка выключена, алерты по-прежнему
пишутся в БД и уходят по WebSocket.

Сообщения DATA-ONLY: уведомление рисует приложение (каналы, stable id,
группировка) — иначе в background Android покажет системное уведомление
без нашего id и канала, и дедупликация сломается.
"""
import asyncio
import logging
import os
from datetime import timedelta

from app.config import settings

log = logging.getLogger("miot.push")

_app = None
_enabled: bool | None = None


def enabled() -> bool:
    global _app, _enabled
    if _enabled is not None:
        return _enabled
    path = settings.fcm_credentials
    if not path or not os.path.exists(path):
        log.warning("FCM выключен: нет ключа сервисного аккаунта (FCM_CREDENTIALS=%r)", path)
        _enabled = False
        return False
    try:
        import firebase_admin
        from firebase_admin import credentials
        _app = firebase_admin.initialize_app(credentials.Certificate(path))
        _enabled = True
        log.info("FCM включён: проект %s", _app.project_id)
    except Exception as exc:  # noqa: BLE001
        log.error("FCM не инициализирован: %s", exc)
        _enabled = False
    return _enabled


# INVALID_ARGUMENT целиком не годится: так же отвечают на ошибку в payload —
# удалили бы рабочие токены. Только явное «токен недействителен».
DEAD_TOKEN_CODES = {"registration-token-not-registered", "NOT_FOUND", "UNREGISTERED"}
DEAD_TOKEN_TEXT = ("not a valid fcm registration token", "requested entity was not found")


def _message(token: str, data: dict[str, str], level: str):
    from firebase_admin import messaging
    critical = level == "critical"
    return messaging.Message(
        token=token,
        data=data,
        android=messaging.AndroidConfig(
            # high будит устройство из Doze; для info — normal (бережём батарею
            # и квоту high-priority, которую Android урезает «шумным» приложениям)
            priority="high" if level != "info" else "normal",
            ttl=timedelta(minutes=30) if critical else timedelta(hours=4),
            collapse_key=data["dedup_key"][:64],
        ),
        apns=messaging.APNSConfig(
            headers={"apns-priority": "10" if level != "info" else "5",
                     "apns-push-type": "background",
                     "apns-collapse-id": data["dedup_key"][:64]},
            payload=messaging.APNSPayload(aps=messaging.Aps(
                content_available=True, thread_id=data["device_id"])),
        ),
    )


def _send_sync(tokens: list[str], data: dict[str, str], level: str) -> list[str]:
    """Возвращает мёртвые токены (их надо удалить)."""
    from firebase_admin import messaging
    dead = []
    resp = messaging.send_each([_message(t, data, level) for t in tokens], app=_app)
    for token, r in zip(tokens, resp.responses):
        if not r.success:
            code = getattr(r.exception, "code", "") or ""
            log.warning("FCM отказ %s…: %s %s", token[:12], code, r.exception)
            text = str(r.exception).lower()
            if code in DEAD_TOKEN_CODES or any(t in text for t in DEAD_TOKEN_TEXT):
                dead.append(token)
    log.info("FCM: %d/%d доставлено в FCM", resp.success_count, len(tokens))
    return dead


async def send(tokens: list[str], data: dict[str, str], level: str) -> list[str]:
    if not tokens or not enabled():
        return []
    return await asyncio.to_thread(_send_sync, tokens, data, level)

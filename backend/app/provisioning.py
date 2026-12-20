"""Lab 10: общие примитивы provisioning — без HTTP, чтобы тестировать отдельно.

* формат QR `MIOT:1|<device_id>|<claim_secret>|<model>|<crc8>`;
* хеширование секретов (в БД только SHA-256);
* rate limiter (Redis, с запасным in-memory вариантом);
* аудит-лог;
* вычисление состояния синхронизации desired/reported.
"""
import hashlib
import logging
import secrets
import time
import uuid
from datetime import datetime, timedelta, timezone
from typing import Any

from fastapi import HTTPException, Request
from sqlalchemy.ext.asyncio import AsyncSession

from app import cache
from app.models import AuditLog

log = logging.getLogger("miot.provisioning")
UTC = timezone.utc

QR_PREFIX = "MIOT:"
QR_VERSION = 1

# Сколько живёт pop-токен после того, как устройство его вернуло через брокер
PRESENCE_WINDOW = timedelta(minutes=5)
# Через сколько неподтверждённая конфигурация считается «не принятой»
CONFIG_APPLY_TIMEOUT = timedelta(seconds=60)
# Срок кода передачи устройства новому владельцу
TRANSFER_TTL = timedelta(hours=24)
# Конфигурация, которую устройство получает сразу после claim
DEFAULT_CONFIG: dict[str, Any] = {"telemetry_interval": 10}
# Поля, которые уходят устройству (остальные — атрибуты в облаке)
DEVICE_CONFIG_FIELDS = ("telemetry_interval", "threshold_low", "threshold_high")


def utcnow() -> datetime:
    return datetime.now(UTC)


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def digest_eq(stored_hash: str | None, value: str) -> bool:
    """Сравнение за постоянное время: по времени ответа нельзя подбирать секрет."""
    if not stored_hash:
        # всё равно считаем хеш, чтобы ветка «нет хеша» не была быстрее
        secrets.compare_digest(sha256_hex(value), "0" * 64)
        return False
    return secrets.compare_digest(stored_hash, sha256_hex(value))


def new_claim_secret() -> str:
    # 128 бит энтропии; алфавит base64url не содержит «|» — разделителя QR
    return secrets.token_urlsafe(16)


def new_device_key(device_id: uuid.UUID) -> str:
    return f"p-{device_id.hex[:10]}"


# ------------------------------------------------------------------ QR
def crc8(data: bytes) -> int:
    """CRC-8/SMBUS (poly 0x07, init 0). Тот же алгоритм — в mobile/…/device_qr.dart."""
    crc = 0
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = ((crc << 1) ^ 0x07) & 0xFF if crc & 0x80 else (crc << 1) & 0xFF
    return crc


def qr_payload(device_id: uuid.UUID, claim_secret: str, model: str) -> str:
    body = f"{QR_VERSION}|{device_id}|{claim_secret}|{model}"
    return f"{QR_PREFIX}{body}|{crc8(body.encode()):02x}"


# ------------------------------------------------------------------ ошибки
def fail(status: int, code: str, message: str,
         headers: dict[str, str] | None = None) -> HTTPException:
    """Машиночитаемый code + человекочитаемый message: клиент показывает
    свой текст по code, а не «Error 409»."""
    return HTTPException(status_code=status, detail={"code": code, "message": message},
                         headers=headers)


# ------------------------------------------------------------------ rate limit
_local_windows: dict[str, tuple[int, float]] = {}


async def hit(key: str, limit: int, window_sec: int) -> tuple[bool, int]:
    """Фиксированное окно. Возвращает (разрешено, секунд до сброса окна).
    Redis — общий счётчик для всех копий backend; без Redis — локальный."""
    try:
        r = cache.get_redis()
        full = f"rl:{key}"
        n = await r.incr(full)
        if n == 1:
            await r.expire(full, window_sec)
        ttl = await r.ttl(full)
        return n <= limit, max(int(ttl), 1)
    except Exception:  # noqa: BLE001 — лимит не должен валить запрос без Redis
        now = time.monotonic()
        n, start = _local_windows.get(key, (0, now))
        if now - start >= window_sec:
            n, start = 0, now
        n += 1
        _local_windows[key] = (n, start)
        return n <= limit, max(int(window_sec - (now - start)), 1)


async def peek(key: str, limit: int) -> tuple[bool, int]:
    """Проверить лимит, не увеличивая счётчик (для счётчика неудач)."""
    try:
        r = cache.get_redis()
        raw = await r.get(f"rl:{key}")
        if raw is not None and int(raw) >= limit:
            return False, max(int(await r.ttl(f"rl:{key}")), 1)
        return True, 0
    except Exception:  # noqa: BLE001
        n, start = _local_windows.get(key, (0, time.monotonic()))
        return n < limit, 60


def too_many(retry_after: int) -> HTTPException:
    return fail(429, "rate_limited",
                "Слишком много попыток привязки. Повторите позже.",
                headers={"Retry-After": str(retry_after)})


# ------------------------------------------------------------------ аудит
def client_ip(request: Request | None) -> str | None:
    if request is None:
        return None
    fwd = request.headers.get("x-forwarded-for")
    if fwd:
        return fwd.split(",")[0].strip()[:64]
    return request.client.host if request.client else None


def audit(session: AsyncSession, action: str, ok: bool, *,
          device_id: uuid.UUID | None = None, user_id: uuid.UUID | None = None,
          request: Request | None = None, **detail: Any) -> None:
    """Добавить запись в текущую транзакцию (коммитит вызывающий)."""
    session.add(AuditLog(action=action, ok=ok, device_id=device_id, user_id=user_id,
                         ip=client_ip(request),
                         detail={k: v for k, v in detail.items() if v is not None}))
    log.info("audit %s ok=%s device=%s user=%s %s", action, ok, device_id, user_id, detail)


# ------------------------------------------------------------------ digital twin
def sync_state(desired: dict, reported: dict, online: bool,
               desired_at: datetime | None, now: datetime | None = None
               ) -> tuple[str, str | None]:
    """synced | applying | rejected | queued | timeout (+ причина).

    Сравнение по version, а не по значениям: устройство могло округлить
    значение, а ответ на старую версию не должен выглядеть как «применено»."""
    now = now or utcnow()
    d_ver = int(desired.get("version") or 0)
    r_ver = int(reported.get("version") or 0)
    if d_ver == 0 or r_ver >= d_ver:
        return "synced", None
    if int(reported.get("rejected_version") or 0) == d_ver:
        return "rejected", str(reported.get("error") or "rejected")
    if not online:
        return "queued", None
    if desired_at is not None and now - desired_at > CONFIG_APPLY_TIMEOUT:
        return "timeout", "no_report"
    return "applying", None

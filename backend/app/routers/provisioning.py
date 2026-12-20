"""Lab 10: claim / unclaim устройства, конфигурация desired/reported, аудит.

Последовательность (диаграмма 11.1):
  приложение --BLE--> устройство: Wi-Fi + одноразовый pop
  устройство --MQTT--> provisioning/{id}/hello {pop}      (backend запоминает хеш)
  приложение --REST--> POST /devices/claim {id, secret, pop}
  backend: секрет ✓, TTL ✓, не привязано ✓, pop совпал и свежий ✓ → owner
  backend --MQTT--> provisioning/{id}/assign (retained) → устройство уходит
                    в топики арендатора и получает config/desired
"""
import uuid
from datetime import timedelta
from typing import Annotated

from fastapi import APIRouter, Header, HTTPException, Query, Request, Response, status
from sqlalchemy import delete, select
from sqlalchemy.orm import selectinload

from app.config import settings
from app.deps import CurrentUser, DeviceDep, SessionDep
from app.models import AuditLog, Command, Device, Telemetry, Tenant
from app.mqtt import bridge
from app.sync import config_conflicts, name_wins
from app.provisioning import (
    DEFAULT_CONFIG, DEVICE_CONFIG_FIELDS, PRESENCE_WINDOW, TRANSFER_TTL, audit,
    digest_eq, fail, hit, new_claim_secret, new_device_key, peek, qr_payload,
    sha256_hex, sync_state, too_many, utcnow,
)
from app.schemas import (
    AuditEntry, ClaimedDevice, ClaimRequest, ConfigPatch, ConfigRequest, ConfigState,
    ManufactureOut, ManufactureRequest, UnclaimOut,
)

router = APIRouter(prefix="/api/v1/devices", tags=["provisioning"])
factory = APIRouter(prefix="/api/v1/factory", tags=["factory (стенд)"])

FAIL_LIMIT_USER = 10        # неверных секретов на пользователя в час
FAIL_LIMIT_DEVICE = 20      # неверных секретов на устройство в час (распределённый перебор)
CALLS_LIMIT_USER = 60       # всех вызовов claim за 10 минут (ретраи «offline» каждые 3 с)

FACTORY_RESET_HINT = (
    "Чтобы передать устройство: удерживайте кнопку SETUP 10 секунд до мигания "
    "индикатора — устройство забудет Wi-Fi и перейдёт в режим настройки. "
    "Новый владелец сканирует код передачи (он действует 24 часа)."
)


def _default_name(model: str | None, device_id: uuid.UUID) -> str:
    kind = {"ENV-1": "Датчик климата", "RELAY-1": "Умная розетка"}.get(model or "", "Устройство")
    return f"{kind} {device_id.hex[-4:].upper()}"


def _assign_topic(device_id: uuid.UUID) -> str:
    return f"provisioning/{device_id}/assign"


async def _publish_desired(device: Device) -> None:
    # retained: устройство получит конфигурацию и после переподключения
    await bridge.publish(f"{device.topic_prefix}/config/desired",
                         device.config_desired, qos=1, retain=True)


# ====================================================================== claim
@router.post("/claim", response_model=ClaimedDevice, status_code=status.HTTP_201_CREATED,
             summary="Привязать устройство по QR (claim)",
             responses={403: {"description": "invalid_claim"},
                        409: {"description": "already_claimed | device_offline"},
                        410: {"description": "claim_expired"},
                        429: {"description": "rate_limited"}})
async def claim_device(body: ClaimRequest, user: CurrentUser, session: SessionDep,
                       request: Request, response: Response) -> Device:
    ok, retry = await hit(f"claim:all:{user.id}", CALLS_LIMIT_USER, 600)
    if not ok:
        raise too_many(retry)
    for key, limit in ((f"claim:fail:{user.id}", FAIL_LIMIT_USER),
                       (f"claim:fail:dev:{body.device_id}", FAIL_LIMIT_DEVICE)):
        ok, retry = await peek(key, limit)
        if not ok:
            audit(session, "claim_rate_limited", False, device_id=body.device_id,
                  user_id=user.id, request=request)
            await session.commit()
            raise too_many(retry)

    device = await session.scalar(
        select(Device).options(selectinload(Device.tenant))
        .where(Device.id == body.device_id).with_for_update())

    async def reject(status_code: int, code: str, message: str, *, count: bool = False):
        audit(session, "claim_failed", False, device_id=body.device_id, user_id=user.id,
              request=request, reason=code)
        await session.commit()
        if count:   # в лимит перебора идут только неверные секреты
            await hit(f"claim:fail:{user.id}", FAIL_LIMIT_USER, 3600)
            await hit(f"claim:fail:dev:{body.device_id}", FAIL_LIMIT_DEVICE, 3600)
        raise fail(status_code, code, message)

    # Несуществующее устройство и неверный секрет неразличимы — иначе
    # эндпоинт превращается в перечислитель выпущенных device_id.
    if device is None:
        await reject(403, "invalid_claim", "Код устройства не подходит.", count=True)

    current_ok = digest_eq(device.claim_secret_hash, body.claim_secret)
    retired_ok = not current_ok and digest_eq(device.retired_secret_hash, body.claim_secret)
    if not current_ok and not retired_ok:
        await reject(403, "invalid_claim", "Код устройства не подходит.", count=True)

    if device.tenant_id is not None:
        if device.tenant_id == user.tenant_id:
            # Повтор после потерянного ответа: тот же результат, без побочных эффектов
            response.status_code = status.HTTP_200_OK
            return device
        await reject(409, "already_claimed", "Устройство привязано к другому аккаунту.")

    if device.claim_expires_at is not None and device.claim_expires_at <= utcnow():
        await reject(410, "claim_expired", "Срок действия кода истёк.")

    # Proof-of-presence: устройство только что вышло в сеть и вернуло pop,
    # который знает лишь телефон, передавший Wi-Fi по BLE. Фото QR из
    # магазина не поможет: у злоумышленника нет этого pop.
    fresh = (device.pop_seen_at is not None
             and utcnow() - device.pop_seen_at <= PRESENCE_WINDOW)
    if not fresh or not digest_eq(device.pop_hash, body.pop):
        # не считаем неудачей: клиент ретраит, пока устройство подключается
        raise fail(409, "device_offline",
                   "Устройство ещё не вышло на связь. Повторите через несколько секунд.")

    tenant = await session.get(Tenant, user.tenant_id)
    now = utcnow()
    device.tenant_id = user.tenant_id
    device.tenant = tenant
    device.owner_id = user.id
    device.claimed_at = now
    device.state = "active"
    device.name = body.name or _default_name(device.model, device.id)
    device.room = body.room
    device.device_key = device.device_key or new_device_key(device.id)
    # Ротация: секрет с наклейки больше не привязывает устройство
    device.retired_secret_hash = device.claim_secret_hash
    device.claim_secret_hash = sha256_hex(new_claim_secret())
    device.claim_expires_at = None
    device.pop_hash = None
    device.config_desired = {**DEFAULT_CONFIG, "version": 1}
    device.config_reported = {}
    device.config_desired_at = now
    audit(session, "claim_success", True, device_id=device.id, user_id=user.id,
          request=request, tenant=tenant.slug)
    await session.commit()

    await bridge.publish(_assign_topic(device.id), {
        "tenant": tenant.slug, "device_key": device.device_key,
        "ts": now.isoformat(),
    }, qos=1, retain=True)
    await _publish_desired(device)
    return device


# ==================================================================== unclaim
@router.delete("/{device_id}/claim", response_model=UnclaimOut,
               summary="Удалить устройство из аккаунта (unclaim)")
async def unclaim_device(device: DeviceDep, user: CurrentUser, session: SessionDep,
                         request: Request) -> UnclaimOut:
    if device.owner_id is not None and device.owner_id != user.id and user.role != "admin":
        raise fail(403, "not_owner", "Удалить устройство может только владелец.")
    out = await _revoke(session, device, reason="unclaim", user_id=user.id, request=request)
    await session.commit()
    return out


async def _revoke(session, device: Device, *, reason: str, user_id, request) -> UnclaimOut:
    """Ревокация: устройство теряет владельца, данные прежнего владельца
    удаляются, секрет ротируется, устройство получает команду забыть арендатора."""
    old_prefix = device.topic_prefix if device.tenant is not None else None
    secret = new_claim_secret()
    expires = utcnow() + TRANSFER_TTL

    # Телеметрия — персональные данные (присутствие дома по датчику движения):
    # новый владелец не должен видеть историю прежнего.
    await session.execute(delete(Telemetry).where(Telemetry.device_id == device.id))
    await session.execute(delete(Command).where(Command.device_id == device.id))

    device.tenant_id = None
    device.tenant = None
    device.owner_id = None
    device.claimed_at = None
    device.state = "unclaimed"
    device.online = False
    device.room = None
    device.config_desired, device.config_reported = {}, {}
    device.config_desired_at = None
    device.pop_hash = device.pop_seen_at = None
    device.claim_secret_hash = sha256_hex(secret)
    device.retired_secret_hash = None
    device.claim_expires_at = expires
    audit(session, reason, True, device_id=device.id, user_id=user_id, request=request)

    bridge.forget(device.id)
    await bridge.publish(_assign_topic(device.id), {"revoked": True, "reason": reason},
                         qos=1, retain=True)
    if old_prefix:   # убрать retained-конфигурацию старого арендатора у брокера
        await bridge.clear_retained(f"{old_prefix}/config/desired")
    return UnclaimOut(device_id=device.id,
                      transfer_qr=qr_payload(device.id, secret, device.model or "ENV-1"),
                      transfer_expires_at=expires,
                      factory_reset_hint=FACTORY_RESET_HINT)


# ============================================================== конфигурация
def _state(device: Device) -> ConfigState:
    desired = device.config_desired or {}
    reported = device.config_reported or {}
    sync, reason = sync_state(desired, reported, device.online, device.config_desired_at)
    return ConfigState(name=device.name, room=device.room, online=device.online,
                       desired=desired, reported=reported, sync=sync, reason=reason,
                       desired_at=device.config_desired_at,
                       name_updated_at=device.name_updated_at)


@router.get("/{device_id}/config", response_model=ConfigState,
            summary="Digital twin: desired, reported и состояние синхронизации")
async def get_config(device: DeviceDep) -> ConfigState:
    return _state(device)


async def _apply_patch(body: ConfigPatch, device: Device, session) -> ConfigState:
    desired = dict(device.config_desired or {})

    # Lab 12: правка из offline-очереди — конфликт по полям (version-based).
    # Проверяем ДО любых изменений: при 409 не меняется ничего, включая имя.
    changes = {k: getattr(body, k) for k in DEVICE_CONFIG_FIELDS if getattr(body, k) is not None}
    changes.update({k: None for k in body.clear if k in DEVICE_CONFIG_FIELDS})
    conflicts = config_conflicts(desired, base_version=body.base_version, base=body.base,
                                 changes=changes)
    if conflicts:
        raise HTTPException(status_code=409, detail={
            "code": "version_conflict",
            "message": "Конфигурация изменена на сервере после вашей правки.",
            "fields": conflicts,
            "server": {k: desired.get(k) for k in conflicts},
            "version": int(desired.get("version") or 0),
        })

    if body.name is not None:
        name = body.name.strip()
        # last-write-wins: более поздняя правка имени на сервере не затирается
        if name != device.name and name_wins(server_changed_at=device.name_updated_at,
                                             client_changed_at=body.name_changed_at):
            device.name = name
            device.name_updated_at = body.name_changed_at or utcnow()
    if "room" in body.model_fields_set:
        device.room = (body.room or "").strip() or None

    before = {k: desired.get(k) for k in DEVICE_CONFIG_FIELDS}
    for k in DEVICE_CONFIG_FIELDS:
        v = getattr(body, k)
        if v is not None:
            desired[k] = v
    for k in body.clear:
        if k in DEVICE_CONFIG_FIELDS:
            desired.pop(k, None)
    lo, hi = desired.get("threshold_low"), desired.get("threshold_high")
    if lo is not None and hi is not None and lo >= hi:
        raise fail(422, "threshold_order", "Нижний порог должен быть меньше верхнего.")

    changed = {k: desired.get(k) for k in DEVICE_CONFIG_FIELDS} != before
    from app.alerts import service as alert_service   # новые пороги — в rule engine
    alert_service.invalidate(device.id)
    if changed:
        # version монотонно растёт: устройство игнорирует конфигурацию старее своей,
        # а UI отличает ответ на старую версию от ответа на новую.
        desired["version"] = int(desired.get("version") or 0) + 1
        device.config_desired = desired
        device.config_desired_at = utcnow()
    await session.commit()
    if changed:
        await _publish_desired(device)
    return _state(device)


@router.patch("/{device_id}/config", response_model=ConfigState,
              summary="Изменить конфигурацию (имя/помещение — сразу, остальное — через устройство)")
async def patch_config(body: ConfigPatch, device: DeviceDep, session: SessionDep) -> ConfigState:
    return await _apply_patch(body, device, session)


@router.put("/{device_id}/config", response_model=ConfigState,
            summary="Совместимость с Lab 6: то же, что PATCH")
async def put_config(body: ConfigRequest, device: DeviceDep, session: SessionDep) -> ConfigState:
    return await _apply_patch(ConfigPatch(**body.model_dump(exclude_none=True)), device, session)


@router.get("/{device_id}/audit", response_model=list[AuditEntry],
            summary="Аудит claim/unclaim по устройству")
async def device_audit(device: DeviceDep, session: SessionDep,
                       limit: Annotated[int, Query(ge=1, le=200)] = 50) -> list[AuditLog]:
    rows = await session.scalars(select(AuditLog).where(AuditLog.device_id == device.id)
                                 .order_by(AuditLog.ts.desc()).limit(limit))
    return list(rows)


# ========================================================= «завод» (только стенд)
def _factory_auth(token: str | None) -> None:
    from secrets import compare_digest
    if not settings.factory_token or not compare_digest(token or "", settings.factory_token):
        raise fail(401, "factory_auth", "Нужен заголовок X-Factory-Token.")


@factory.post("/devices", response_model=ManufactureOut, status_code=201,
              summary="Выпустить устройство: секрет показывается один раз")
async def manufacture(body: ManufactureRequest, session: SessionDep, request: Request,
                      x_factory_token: Annotated[str | None, Header()] = None) -> ManufactureOut:
    _factory_auth(x_factory_token)
    device_id = uuid.uuid4()
    secret = new_claim_secret()
    expires = utcnow() + timedelta(minutes=body.ttl_minutes)
    device = Device(id=device_id, tenant_id=None, device_key=new_device_key(device_id),
                    name=body.name or _default_name(body.model, device_id), model=body.model,
                    state="unclaimed", online=False, config_desired={}, config_reported={},
                    claim_secret_hash=sha256_hex(secret), claim_expires_at=expires)
    session.add(device)
    audit(session, "manufactured", True, device_id=device_id, request=request,
          model=body.model, ttl_minutes=body.ttl_minutes)
    await session.commit()
    return ManufactureOut(device_id=device_id, model=body.model, claim_secret=secret,
                          claim_expires_at=expires,
                          qr_payload=qr_payload(device_id, secret, body.model))


@factory.post("/devices/{device_id}/reset", response_model=ManufactureOut,
              summary="Factory reset (физический доступ к кнопке): ревокация + новый код")
async def factory_reset(device_id: uuid.UUID, session: SessionDep, request: Request,
                        x_factory_token: Annotated[str | None, Header()] = None,
                        ttl_minutes: Annotated[int, Query(ge=0, le=60 * 24 * 365)] = 60 * 24
                        ) -> ManufactureOut:
    _factory_auth(x_factory_token)
    device = await session.scalar(select(Device).options(selectinload(Device.tenant))
                                  .where(Device.id == device_id))
    if device is None:
        raise fail(404, "not_found", "Device not found")
    await _revoke(session, device, reason="factory_reset", user_id=None, request=request)
    secret = new_claim_secret()
    device.claim_secret_hash = sha256_hex(secret)
    device.claim_expires_at = utcnow() + timedelta(minutes=ttl_minutes)
    await session.commit()
    return ManufactureOut(device_id=device.id, model=device.model or "ENV-1",
                          claim_secret=secret, claim_expires_at=device.claim_expires_at,
                          qr_payload=qr_payload(device.id, secret, device.model or "ENV-1"))

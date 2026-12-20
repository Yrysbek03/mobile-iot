"""Lab 12: чистая логика синхронизации (без БД) — курсор pull, TTL команд,
конфликты desired-конфигурации, last-write-wins для имени.

Решения и таблица сценариев — docs/architecture/offline-sync.md.
"""
import base64
import binascii
import json
from datetime import datetime, timezone
from typing import Any, Iterable

UTC = timezone.utc
ENTITIES = ("devices", "commands", "alerts")

# keyset-позиция по сущности: (updated_at, id строкой)
Position = tuple[datetime, str]
Cursor = dict[str, Position]


class BadCursor(ValueError):
    """Курсор не наш или испорчен — клиент должен начать полную синхронизацию."""


def _utc(ts: datetime) -> datetime:
    return ts if ts.tzinfo else ts.replace(tzinfo=UTC)


def encode_cursor(pos: Cursor) -> str:
    """Непрозрачная для клиента строка: base64url(JSON) без padding."""
    raw = json.dumps({k: [_utc(ts).isoformat(), i] for k, (ts, i) in sorted(pos.items())},
                     separators=(",", ":")).encode()
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def decode_cursor(cursor: str | None) -> Cursor:
    if not cursor:
        return {}
    try:
        raw = base64.urlsafe_b64decode(cursor + "=" * (-len(cursor) % 4))
        data = json.loads(raw)
    except (binascii.Error, ValueError, UnicodeDecodeError) as exc:
        raise BadCursor(str(exc)) from None
    if not isinstance(data, dict):
        raise BadCursor("not an object")
    out: Cursor = {}
    for key, val in data.items():
        if key not in ENTITIES or not isinstance(val, list) or len(val) != 2 \
                or not isinstance(val[0], str) or not isinstance(val[1], str):
            raise BadCursor(f"bad entry {key!r}")
        try:
            out[key] = (_utc(datetime.fromisoformat(val[0])), val[1])
        except ValueError:
            raise BadCursor(f"bad timestamp in {key!r}") from None
    return out


def advance(pos: Cursor, entity: str, rows: Iterable[Position]) -> Cursor:
    """Сдвинуть позицию сущности на последнюю выданную строку (rows уже
    отсортированы по (updated_at, id)). Нет строк — позиция прежняя."""
    last = None
    for last in rows:
        pass
    if last is None:
        return dict(pos)
    return {**pos, entity: (_utc(last[0]), str(last[1]))}


# ------------------------------------------------------------------ команды
def command_ttl_left(expires_at: datetime | None, now: datetime, ttl_sec: int) -> int | None:
    """TTL, с которым команду можно публиковать устройству, или None — просрочена.

    Outbox отправляет команду спустя время после нажатия: устройству уходит
    остаток срока, а не исходный TTL, иначе «включить через 6 часов» выполнится.
    """
    if expires_at is None:
        return ttl_sec
    left = (_utc(expires_at) - _utc(now)).total_seconds()
    if left < 1:
        return None
    return min(ttl_sec, int(left))


# ------------------------------------------------------------------ конфигурация
def config_conflicts(server: dict[str, Any], *, base_version: int | None,
                     base: dict[str, Any] | None, changes: dict[str, Any]) -> list[str]:
    """Поля, по которым правка клиента конфликтует с сервером.

    Конфликт по полю k: версия сервера ушла вперёд от base_version, значение
    на сервере уже не то, что видел пользователь (base[k]), и не совпадает
    с тем, что он хочет поставить (тогда это одинаковое решение — не конфликт).
    Клиент без base_version (Lab 10) не проверяется — прежнее поведение.
    """
    if base_version is None:
        return []
    if int(server.get("version") or 0) == base_version:
        return []
    base = base or {}
    out = []
    for k, mine in changes.items():
        theirs = server.get(k)
        if theirs != base.get(k) and theirs != mine:
            out.append(k)
    return sorted(out)


def name_wins(*, server_changed_at: datetime | None, client_changed_at: datetime | None) -> bool:
    """Last-write-wins для имени: принять имя клиента, если его правка не старее
    последней правки на сервере. Без меток времени — обычная запись."""
    if server_changed_at is None or client_changed_at is None:
        return True
    return _utc(client_changed_at) >= _utc(server_changed_at)

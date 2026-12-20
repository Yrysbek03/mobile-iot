#!/usr/bin/env python3
"""Lab 12, этап 1: проверка backend-части offline-sync на живом стенде.

GET /api/v1/sync (полный pull, курсор, keyset-пагинация, битый курсор, BOLA),
команды из очереди (410 expired, остаток TTL, идемпотентность после истечения),
PATCH config (409 version_conflict по полю, слияние, last-write-wins имени).

  .venv/bin/python scripts/lab12_sync_check.py   (./run.sh sync-check → docs/lab12/sync-checks.txt)
"""
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone

API = os.environ.get("API", "http://localhost:8000")
UTC = timezone.utc
RESULTS: list[tuple[str, bool]] = []


def http(method, path, token=None, body=None):
    req = urllib.request.Request(API + path, method=method,
                                 data=None if body is None else json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json",
                                          **({"Authorization": f"Bearer {token}"} if token else {})})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            raw = r.read()
            return r.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except json.JSONDecodeError:
            return e.code, raw.decode(errors="replace")


def check(name, ok, info=""):
    RESULTS.append((name, ok))
    print(f"{'PASS' if ok else 'FAIL'}  {name}  {info}", flush=True)


def iso(dt):
    return dt.astimezone(UTC).isoformat().replace("+00:00", "Z")


def login(email, pw):
    return http("POST", "/api/v1/auth/login", body={"email": email, "password": pw})[1]["access_token"]


def pull(token, cursor=None, limit=200):
    q = {"limit": limit, **({"cursor": cursor} if cursor else {})}
    return http("GET", "/api/v1/sync?" + urllib.parse.urlencode(q), token)


def main():
    a = login("demo@miot.local", "demo12345")
    b = login("other@miot.local", "other12345")

    # ------------------------------------------------------------ pull
    print("== GET /api/v1/sync")
    t0 = time.perf_counter()
    code, full = pull(a)
    ms = (time.perf_counter() - t0) * 1000
    keys = sorted(d["device_key"] for d in full["devices"])
    check("полный pull: 200, full=true, устройства тенанта t1", code == 200 and full["full"] and
          "dev-000" in keys, f"{len(keys)} устройств, {len(full['commands'])} команд, "
          f"{len(full['alerts'])} алертов, {ms:.0f} мс")
    _, bfull = pull(b)
    # сравнение по UUID: device_key уникален только внутри тенанта
    a_ids = {d["id"] for d in full["devices"]}
    b_ids = {d["id"] for d in bfull["devices"]}
    a_cmds = {c["command_id"] for c in full["commands"]}
    check("BOLA: pull пользователя t2 не содержит устройств/команд/алертов t1",
          not (a_ids & b_ids) and not (a_cmds & {c["command_id"] for c in bfull["commands"]})
          and all(c["device_id"] in b_ids or c["device_id"] not in a_ids for c in bfull["commands"])
          and not ({x["id"] for x in full["alerts"]} & {x["id"] for x in bfull["alerts"]}),
          f"t2: {len(b_ids)} устройств, {len(bfull['commands'])} команд")

    # пагинация: limit=1 обходит все устройства без потерь и повторов
    # Обход идёт секунды, а стенд живой: устройство, изменившееся во время обхода, законно
    # приходит ещё раз (его updated_at стал больше курсора). Инвариант keyset-sync:
    # каждое устройство — хотя бы раз, повтор — только с более новым updated_at.
    seen, last, repeats_ok, cur, pages = [], {}, True, None, 0
    while True:
        _, page = pull(a, cur, limit=1)
        for d in page["devices"]:
            k, u = d["device_key"], d.get("updated_at") or ""
            if k in last and not u > last[k]:
                repeats_ok = False
            last[k] = u
            seen.append(k)
        cur, pages = page["cursor"], pages + 1
        if not page["has_more"] or pages > 1000:
            break
    dup = len(seen) - len(set(seen))
    check("keyset-пагинация limit=1: каждое устройство есть, повтор только после изменения",
          set(keys) <= set(seen) and repeats_ok,
          f"{pages} страниц, повторов {dup} (изменились во время обхода)")

    time.sleep(1.2)                       # окно оседания 1 с
    _, inc = pull(a, full["cursor"])
    check("инкрементальный pull с курсором: full=false", inc["full"] is False,
          f"изменилось: {len(inc['devices'])} устр., {len(inc['commands'])} команд")

    code, body = pull(a, "bm90LWEtY3Vyc29y")
    check("битый курсор → 422 bad_cursor", code == 422 and body["detail"]["code"] == "bad_cursor",
          f"HTTP {code}")

    # ------------------------------------------------------------ команды из очереди
    print("\n== POST /commands из offline-очереди")
    now = datetime.now(UTC)
    old = {"command_id": str(uuid.uuid4()), "type": "relay", "params": {"on": True},
           "ttl_sec": 120, "client_ts": iso(now),
           "created_at": iso(now - timedelta(hours=6)),
           "expires_at": iso(now - timedelta(hours=6) + timedelta(seconds=120))}
    code, body = http("POST", "/api/v1/devices/dev-000/commands", a, old)
    check("команда 6 ч в очереди (TTL 120 с) → 410 expired, не публикуется", code == 410 and
          body["detail"]["code"] == "expired", f"HTTP {code}")
    _, hist = http("GET", "/api/v1/devices/dev-000/commands?limit=50", a)
    check("просроченной команды нет в истории устройства",
          all(c["command_id"] != old["command_id"] for c in hist))

    fresh = {"command_id": str(uuid.uuid4()), "type": "identify", "params": {},
             "ttl_sec": 30, "client_ts": iso(now), "created_at": iso(now - timedelta(seconds=10)),
             "expires_at": iso(now + timedelta(seconds=20))}
    code, body = http("POST", "/api/v1/devices/dev-000/commands", a, fresh)
    check("команда в пределах срока → 202, устройству уходит остаток TTL",
          code == 202 and body["ttl_sec"] <= 20 and body["expires_at"] is not None,
          f"HTTP {code}, ttl_sec={body.get('ttl_sec') if isinstance(body, dict) else body}")

    # повтор той же команды уже после её срока (ответ потерялся) — не 410
    late = {**fresh, "client_ts": iso(now), "expires_at": iso(now - timedelta(seconds=1))}
    code, body2 = http("POST", "/api/v1/devices/dev-000/commands", a, late)
    check("повтор принятой команды после истечения срока → та же команда (идемпотентность)",
          code == 202 and body2["command_id"] == fresh["command_id"], f"HTTP {code}")

    stale = {**fresh, "command_id": str(uuid.uuid4()), "client_ts": iso(now - timedelta(hours=1))}
    code, _ = http("POST", "/api/v1/devices/dev-000/commands", a, stale)
    check("client_ts = время нажатия час назад → 422 (поэтому client_ts = момент отправки)",
          code == 422, f"HTTP {code}")

    time.sleep(3)
    _, inc2 = pull(a, inc["cursor"])
    got = {c["command_id"]: c for c in inc2["commands"]}
    check("принятая команда приходит в pull по курсору (updated_at от триггера)",
          fresh["command_id"] in got, f"status={got.get(fresh['command_id'], {}).get('status')}")

    # ------------------------------------------------------------ конфигурация
    print("\n== PATCH /config: конфликты и LWW")
    dev = "dev-001"
    _, st = http("GET", f"/api/v1/devices/{dev}/config", a)
    v0 = int(st["desired"].get("version") or 0)
    orig = {k: st["desired"].get(k) for k in ("threshold_high", "telemetry_interval")}
    orig_name = st["name"]

    # база: пользователь видит порог 25
    _, st = http("PATCH", f"/api/v1/devices/{dev}/config", a, {"threshold_high": 25.0})
    base_v = int(st["desired"]["version"])
    # owner на сервере ставит 30
    _, st = http("PATCH", f"/api/v1/devices/{dev}/config", a, {"threshold_high": 30.0})
    code, body = http("PATCH", f"/api/v1/devices/{dev}/config", a,
                      {"threshold_high": 27.0, "base_version": base_v, "base": {"threshold_high": 25.0}})
    d = body.get("detail", {}) if isinstance(body, dict) else {}
    check("порог 25→27 офлайн, на сервере уже 30 → 409 version_conflict",
          code == 409 and d.get("code") == "version_conflict" and d.get("fields") == ["threshold_high"]
          and d.get("server") == {"threshold_high": 30.0}, f"HTTP {code} {d.get('fields')} server={d.get('server')}")
    _, st = http("GET", f"/api/v1/devices/{dev}/config", a)
    check("при конфликте ничего не изменилось (порог 30)", st["desired"]["threshold_high"] == 30.0)

    code, st = http("PATCH", f"/api/v1/devices/{dev}/config", a,
                    {"telemetry_interval": 7, "base_version": base_v, "base": {"telemetry_interval": orig["telemetry_interval"]}})
    check("сервер менял другое поле → слияние (200)", code == 200 and st["desired"]["telemetry_interval"] == 7
          and st["desired"]["threshold_high"] == 30.0, f"HTTP {code}")

    code, st = http("PATCH", f"/api/v1/devices/{dev}/config", a,
                    {"threshold_high": 30.0, "base_version": base_v, "base": {"threshold_high": 25.0}})
    check("то же значение на обеих сторонах → не конфликт", code == 200, f"HTTP {code}")

    t_server = datetime.now(UTC)
    http("PATCH", f"/api/v1/devices/{dev}/config", a, {"name": "Имя сервера", "name_changed_at": iso(t_server)})
    _, st = http("PATCH", f"/api/v1/devices/{dev}/config", a,
                 {"name": "Старое офлайн-имя", "name_changed_at": iso(t_server - timedelta(hours=2))})
    check("LWW: офлайн-переименование старее серверного → имя сервера", st["name"] == "Имя сервера",
          st["name"])
    _, st = http("PATCH", f"/api/v1/devices/{dev}/config", a,
                 {"name": "Новое имя", "name_changed_at": iso(datetime.now(UTC))})
    check("LWW: более позднее переименование → принято", st["name"] == "Новое имя", st["name"])

    # вернуть как было
    restore = {"name": orig_name, "name_changed_at": iso(datetime.now(UTC))}
    restore.update({k: v for k, v in orig.items() if v is not None})
    restore["clear"] = [k for k, v in orig.items() if v is None]
    http("PATCH", f"/api/v1/devices/{dev}/config", a, restore)
    print(f"(восстановлено: {restore}; версия была {v0})")

    ok = sum(1 for _, r in RESULTS if r)
    print(f"\nИТОГО: {ok}/{len(RESULTS)} PASS")
    return 0 if ok == len(RESULTS) else 1


if __name__ == "__main__":
    sys.exit(main())

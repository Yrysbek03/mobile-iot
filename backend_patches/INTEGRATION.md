# Интеграция backend-патчей

Ваш `backend/` из шаблона курса я не видел, поэтому изменения сервера даны
отдельными модулями. Скопируйте `backend_patches/app/*` в `backend/app/` и
подключите, как описано ниже. Пути импортов поправьте под свой проект.

| Модуль | Лаба | Что сделать |
|---|---|---|
| `middleware/request_id.py` | 4 | `app.add_middleware(RequestIdMiddleware)` — заголовок `X-Request-ID` в каждом ответе |
| `middleware/etag.py` | 4 adv | в `GET /api/v1/devices` вернуть `etag_json(request, items)` |
| `auth/refresh_rotation.py` | 5 | если в шаблоне ротации/reuse detection нет — использовать `RefreshStore` в `/auth/refresh`, `/auth/logout`, `/auth/logout-all` |
| `realtime/ws_hub.py` | 7 | заменить шаблонный `/ws/telemetry`; в ingest после записи в БД вызвать `await publish_telemetry(point)` |

## ws_hub: обязательные привязки

```python
# main.py
from app.realtime import ws_hub
from app.core.security import decode_access_token      # ваша функция
from app.repositories.devices import device_ids_of     # ваша функция

async def _decode(token):            # -> user_id | None
    try:
        return str(decode_access_token(token)["sub"])
    except Exception:
        return None

ws_hub.configure(decoder=_decode, lookup=device_ids_of)  # lookup(user_id) -> set[str]
app.include_router(ws_hub.router)

@app.on_event("startup")
async def _startup():
    await ws_hub.start_fanout(os.environ.get("REDIS_URL"))   # redis://redis:6379/0

@app.on_event("shutdown")
async def _shutdown():
    await ws_hub.stop_fanout()
```

В MQTT-ingest (где сообщение телеметрии уже провалидировано и записано):

```python
await ws_hub.publish_telemetry({
    "device_id": device_id, "metric": metric, "value": value,
    "unit": unit, "ts": ts_iso,
})
# и на изменение статуса (LWT/online):
await ws_hub.publish_status(device_id, "offline")
```

## Проверка fan-out на 2 инстансах (Lab 7 adv)

```bash
docker compose up -d --scale backend=2      # порт backend не должен быть жёстко проброшен; используйте nginx/traefik
websocat ws://localhost:8000/ws/telemetry   # затем {"op":"auth","token":"..."} и subscribe
```

Сообщение, принятое одним инстансом, приходит клиентам обоих — через Redis.

## Тесты

`pytest backend_patches/tests` (нужны fastapi, httpx, pyjwt) — протокол,
проверка владения (BOLA), лимит 50, маршрутизация хаба.

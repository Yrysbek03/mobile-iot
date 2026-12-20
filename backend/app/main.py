"""Точка входа backend'а учебного стенда Mobile IoT."""
import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from app import cache
from app.config import settings
from app.mqtt import bridge
from app.realtime import ws_hub, wiring
from app.alerts import service as alert_service
from app.routers import alerts, analytics, auth, devices, health, provisioning, sync
from app.seed import seed_demo_user

logging.basicConfig(
    level=settings.log_level.upper(),
    format="%(asctime)s %(levelname)-8s %(name)s: %(message)s",
)
log = logging.getLogger("miot")


@asynccontextmanager
async def lifespan(app: FastAPI):
    if settings.seed_demo:
        try:
            await seed_demo_user()
        except Exception as exc:  # noqa: BLE001 — стенд должен подняться и без сида
            log.warning("seed skipped: %s", exc)
    # Lab 7: WebSocket-хаб; fan-out между инстансами — через Redis pub/sub
    wiring.setup()
    try:
        await ws_hub.start_fanout(settings.redis_url)
    except Exception as exc:  # noqa: BLE001 — без Redis работает в пределах одного инстанса
        log.warning("ws fan-out via redis unavailable: %s", exc)
    if settings.enable_mqtt:
        bridge.start()
        alert_service.start()   # Lab 11: offline-таймауты и эскалация
    log.info("backend started")
    yield
    if settings.enable_mqtt:
        await alert_service.stop()
        await bridge.stop()
    await ws_hub.stop_fanout()
    await cache.close_redis()
    log.info("backend stopped")


app = FastAPI(
    title="Mobile IoT Backend",
    description="Учебный backend курса «Мобильные приложения IoT систем»: "
                "MQTT-ingest в TimescaleDB, JWT-аутентификация, команды и digital twin.",
    version="1.0.0",
    lifespan=lifespan,
)

# Стенд открыт для мобильного/веб-клиента на localhost; в production — список доменов.
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)

app.include_router(health.router)
app.include_router(auth.router)
app.include_router(analytics.router)  # Lab 9: /telemetry/series (до devices: путь конкретнее)
app.include_router(provisioning.router)  # Lab 10: /devices/claim раньше /devices/{id}
app.include_router(provisioning.factory)
app.include_router(alerts.router)          # Lab 11
app.include_router(sync.router)            # Lab 12: offline-sync pull
app.include_router(devices.router)
app.include_router(ws_hub.router)   # Lab 7: /ws/telemetry

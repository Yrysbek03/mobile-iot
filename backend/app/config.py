"""Конфигурация приложения: только из окружения, без хардкода секретов."""
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    # --- инфраструктура ---
    database_url: str = "postgresql+asyncpg://miot:miot_dev_only@postgres:5432/miot"
    redis_url: str = "redis://redis:6379/0"
    mqtt_host: str = "mosquitto"
    mqtt_port: int = 1883
    mqtt_username: str | None = None
    mqtt_password: str | None = None

    # --- безопасность ---
    jwt_secret: str = "change_me_in_env_file"
    jwt_algorithm: str = "HS256"
    access_ttl_minutes: int = 15
    refresh_ttl_days: int = 30
    # Final: самостоятельная регистрация (каждый новый пользователь — свой арендатор);
    # false — только приглашённые/созданные администратором учётки
    allow_registration: bool = True
    # попыток входа на один email за 15 минут (перебор пароля, threat model T-03)
    login_attempts_per_15min: int = 30
    # регистраций с одного IP в час
    register_per_hour_per_ip: int = 5

    log_level: str = "INFO"

    # --- ingest-воркер ---
    # Телеметрия пишется пачками: один INSERT на сотни точек вместо сотни INSERT.
    ingest_batch_size: int = 500
    ingest_flush_interval: float = 1.0
    enable_mqtt: bool = True
    # Устройство, которого нет в БД, создаётся по первому MQTT-сообщению (удобно стенду:
    # dev-000…, push-fg, b-dev). Топик задаёт и тенант, а ACL пинит только device_key (%u),
    # поэтому любое устройство с валидной учёткой может «появиться» в чужом тенанте.
    # В production — false: принимаются только выпущенные и привязанные устройства (Lab 10).
    mqtt_auto_provision: bool = True

    # --- демо-данные учебного стенда ---
    seed_demo: bool = True
    demo_tenant: str = "t1"
    demo_email: str = "demo@miot.local"
    demo_password: str = "demo12345"
    # второй аккаунт другого арендатора: сценарий «устройство уже привязано» (Lab 10)
    other_tenant: str = "t2"
    other_email: str = "other@miot.local"
    other_password: str = "other12345"

    # --- Lab 10: «завод» выпускает устройства через /api/v1/factory.
    # Пустая строка — эндпоинты выключены (так и должно быть в production).
    factory_token: str = "factory-dev-only"

    # --- Lab 11: ключ сервисного аккаунта Firebase (файл-секрет, не в git)
    fcm_credentials: str | None = "/run/secrets/firebase-admin.json"
    # команды: не чаще 30 в минуту на устройство, client_ts не старше ±5 минут
    command_rate_per_min: int = 30
    command_clock_skew_sec: int = 300


settings = Settings()

"""Lab 12: курсор синхронизации (updated_at) и срок жизни команд.

Revision ID: 0005_sync
Revises: 0004_alerts
Create Date: 2026-12-08

* updated_at у devices, commands, alerts + индекс (updated_at, pk) — keyset-курсор
  GET /api/v1/sync. Значение ставит триггер BEFORE UPDATE: строки меняет не только
  API, но и MQTT-мост (статус, ack команды, reported) — забыть обновить поле
  в одном из мест нельзя;
* commands.queued_at / expires_at — команда из offline-очереди: когда нажали и
  до какого момента её ещё можно выполнять (410 expired после);
* devices.name_updated_at — last-write-wins при переименовании.
"""
import sqlalchemy as sa
from alembic import op

revision = "0005_sync"
down_revision = "0004_alerts"
branch_labels = None
depends_on = None

TZ = sa.DateTime(timezone=True)
TABLES = {"devices": "id", "commands": "command_id", "alerts": "id"}


def upgrade() -> None:
    op.execute("""
        CREATE OR REPLACE FUNCTION miot_touch_updated_at() RETURNS trigger AS $$
        BEGIN
            -- clock_timestamp(), а не now(): now() — время начала транзакции,
            -- долгая транзакция поставила бы метку «в прошлом» курсора клиента
            NEW.updated_at := clock_timestamp();
            RETURN NEW;
        END $$ LANGUAGE plpgsql
    """)
    for table, pk in TABLES.items():
        op.add_column(table, sa.Column("updated_at", TZ, nullable=False,
                                       server_default=sa.text("clock_timestamp()")))
        op.create_index(f"ix_{table}_updated_at", table, ["updated_at", pk])
        op.execute(f"""
            CREATE TRIGGER trg_{table}_updated_at BEFORE UPDATE ON {table}
            FOR EACH ROW EXECUTE FUNCTION miot_touch_updated_at()
        """)
    op.add_column("commands", sa.Column("queued_at", TZ))
    op.add_column("commands", sa.Column("expires_at", TZ))
    op.add_column("devices", sa.Column("name_updated_at", TZ))


def downgrade() -> None:
    op.drop_column("devices", "name_updated_at")
    op.drop_column("commands", "expires_at")
    op.drop_column("commands", "queued_at")
    for table in TABLES:
        op.execute(f"DROP TRIGGER IF EXISTS trg_{table}_updated_at ON {table}")
        op.drop_index(f"ix_{table}_updated_at", table_name=table)
        op.drop_column(table, "updated_at")
    op.execute("DROP FUNCTION IF EXISTS miot_touch_updated_at()")

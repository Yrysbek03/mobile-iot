"""Lab 9: материализованные агрегаты телеметрии (continuous aggregates).

Revision ID: 0002_aggregates
Revises: 0001_initial
Create Date: 2026-11-10

telemetry_1m / 15m / 1h / 1d: min, max, avg, count по (device_id, metric, bucket).
График за месяц читает 720 строк telemetry_1h вместо ~260 000 сырых.
"""
from alembic import op

revision = "0002_aggregates"
down_revision = "0001_initial"
branch_labels = None
depends_on = None

# имя, ширина бакета, окно пересчёта (start/end offset), период задания
AGGREGATES = [
    ("telemetry_1m", "1 minute", "3 hours", "1 minute", "1 minute"),
    ("telemetry_15m", "15 minutes", "2 days", "15 minutes", "15 minutes"),
    ("telemetry_1h", "1 hour", "7 days", "1 hour", "1 hour"),
    ("telemetry_1d", "1 day", "35 days", "1 day", "1 day"),
]


def upgrade() -> None:
    # CREATE MATERIALIZED VIEW ... WITH (timescaledb.continuous) нельзя выполнять
    # внутри транзакции — поэтому autocommit.
    with op.get_context().autocommit_block():
        for name, width, start, end, every in AGGREGATES:
            op.execute(f"""
                CREATE MATERIALIZED VIEW IF NOT EXISTS {name}
                WITH (timescaledb.continuous) AS
                SELECT time_bucket(INTERVAL '{width}', ts) AS bucket,
                       device_id,
                       metric,
                       min(value)  AS min_value,
                       max(value)  AS max_value,
                       avg(value)  AS avg_value,
                       count(*)    AS n
                FROM telemetry
                GROUP BY 1, 2, 3
                WITH NO DATA
            """)
            # real-time aggregate: свежий «хвост», ещё не материализованный
            # заданием, досчитывается из сырых данных при запросе
            op.execute(
                f"ALTER MATERIALIZED VIEW {name} SET (timescaledb.materialized_only = false)"
            )
            op.execute(f"""
                SELECT add_continuous_aggregate_policy('{name}',
                    start_offset      => INTERVAL '{start}',
                    end_offset        => INTERVAL '{end}',
                    schedule_interval => INTERVAL '{every}',
                    if_not_exists     => TRUE)
            """)
            op.execute(f"""
                CREATE INDEX IF NOT EXISTS ix_{name}_series
                ON {name} (device_id, metric, bucket DESC)
            """)
        # история, накопленная до миграции
        for name, *_ in AGGREGATES:
            op.execute(f"CALL refresh_continuous_aggregate('{name}', NULL, NULL)")


def downgrade() -> None:
    with op.get_context().autocommit_block():
        for name, *_ in reversed(AGGREGATES):
            op.execute(f"DROP MATERIALIZED VIEW IF EXISTS {name} CASCADE")

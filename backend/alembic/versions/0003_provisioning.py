"""Lab 10: provisioning — claim, proof-of-presence, аудит, desired/reported.

Revision ID: 0003_provisioning
Revises: 0002_aggregates
Create Date: 2026-11-15

* devices.tenant_id становится nullable: выпущенное, но не привязанное
  устройство (state = unclaimed) не принадлежит ни одному арендатору;
* в БД хранится только SHA-256 от claim_secret — сам секрет знает наклейка;
* pop_hash/pop_seen_at — одноразовый токен, который приложение передало
  устройству по BLE, а устройство вернуло через брокер (proof-of-presence);
* audit_log без внешних ключей: запись о споре владения переживает удаление.
"""
import sqlalchemy as sa
from alembic import op
from sqlalchemy.dialects import postgresql

revision = "0003_provisioning"
down_revision = "0002_aggregates"
branch_labels = None
depends_on = None

TZ = sa.DateTime(timezone=True)


def upgrade() -> None:
    op.alter_column("devices", "tenant_id", nullable=True)
    op.add_column("devices", sa.Column("state", sa.String(16), nullable=False,
                                       server_default="active"))
    op.add_column("devices", sa.Column("model", sa.String(24)))
    op.add_column("devices", sa.Column("room", sa.String(40)))
    op.add_column("devices", sa.Column(
        "owner_id", postgresql.UUID(as_uuid=True),
        sa.ForeignKey("users.id", ondelete="SET NULL")))
    op.add_column("devices", sa.Column("claim_secret_hash", sa.String(64)))
    op.add_column("devices", sa.Column("retired_secret_hash", sa.String(64)))
    op.add_column("devices", sa.Column("claim_expires_at", TZ))
    op.add_column("devices", sa.Column("claimed_at", TZ))
    op.add_column("devices", sa.Column("pop_hash", sa.String(64)))
    op.add_column("devices", sa.Column("pop_seen_at", TZ))
    op.add_column("devices", sa.Column("config_desired_at", TZ))
    op.create_index("ix_devices_state", "devices", ["state"])

    op.create_table(
        "audit_log",
        sa.Column("id", sa.BigInteger(), sa.Identity(), primary_key=True),
        sa.Column("ts", TZ, server_default=sa.func.now(), nullable=False),
        sa.Column("action", sa.String(32), nullable=False),
        sa.Column("ok", sa.Boolean(), nullable=False),
        sa.Column("device_id", postgresql.UUID(as_uuid=True)),
        sa.Column("user_id", postgresql.UUID(as_uuid=True)),
        sa.Column("ip", sa.String(64)),
        sa.Column("detail", postgresql.JSONB(), nullable=False,
                  server_default=sa.text("'{}'::jsonb")),
    )
    op.create_index("ix_audit_device_ts", "audit_log", ["device_id", "ts"])
    op.create_index("ix_audit_user_ts", "audit_log", ["user_id", "ts"])


def downgrade() -> None:
    op.drop_table("audit_log")
    op.drop_index("ix_devices_state", table_name="devices")
    for col in ("config_desired_at", "pop_seen_at", "pop_hash", "claimed_at",
                "claim_expires_at", "retired_secret_hash", "claim_secret_hash",
                "owner_id", "room", "model", "state"):
        op.drop_column("devices", col)
    op.execute("DELETE FROM devices WHERE tenant_id IS NULL")
    op.alter_column("devices", "tenant_id", nullable=False)

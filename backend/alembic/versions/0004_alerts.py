"""Lab 11: push-токены, алерты, настройки уведомлений.

Revision ID: 0004_alerts
Revises: 0003_provisioning
Create Date: 2026-11-15

* push_tokens: один токен на установку (install_id), привязан к пользователю;
  при logout удаляется — иначе следующий пользователь телефона получит чужие алерты;
* alerts: инцидент с dedup_key; повтор события обновляет count/last_ts
  (и то же уведомление на телефоне), а не создаёт новый;
* users.notification_prefs: выключенные типы и тихие часы.
"""
import sqlalchemy as sa
from alembic import op
from sqlalchemy.dialects import postgresql

revision = "0004_alerts"
down_revision = "0003_provisioning"
branch_labels = None
depends_on = None

TZ = sa.DateTime(timezone=True)
UUID = postgresql.UUID(as_uuid=True)


def upgrade() -> None:
    op.create_table(
        "push_tokens",
        sa.Column("install_id", sa.String(64), primary_key=True),
        sa.Column("user_id", UUID, sa.ForeignKey("users.id", ondelete="CASCADE"),
                  nullable=False, index=True),
        sa.Column("token", sa.String(512), nullable=False),
        sa.Column("platform", sa.String(16), nullable=False),
        sa.Column("app_version", sa.String(32)),
        sa.Column("transport", sa.String(16), nullable=False, server_default="fcm"),
        sa.Column("updated_at", TZ, server_default=sa.func.now(), nullable=False),
    )
    op.create_table(
        "alerts",
        sa.Column("id", sa.BigInteger(), sa.Identity(), primary_key=True),
        sa.Column("tenant_id", UUID, sa.ForeignKey("tenants.id", ondelete="CASCADE"),
                  nullable=False),
        sa.Column("device_id", UUID, sa.ForeignKey("devices.id", ondelete="CASCADE"),
                  nullable=False),
        sa.Column("type", sa.String(16), nullable=False),
        sa.Column("level", sa.String(16), nullable=False),
        sa.Column("channel", sa.String(32), nullable=False),
        sa.Column("title", sa.String(160), nullable=False),
        sa.Column("body", sa.String(400), nullable=False),
        sa.Column("metric", sa.String(64)),
        sa.Column("value", sa.Float()),
        sa.Column("dedup_key", sa.String(160), nullable=False),
        sa.Column("notification_id", sa.Integer(), nullable=False),
        sa.Column("state", sa.String(16), nullable=False, server_default="active"),
        sa.Column("count", sa.Integer(), nullable=False, server_default="1"),
        sa.Column("pushes", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("escalations", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("first_ts", TZ, server_default=sa.func.now(), nullable=False),
        sa.Column("last_ts", TZ, server_default=sa.func.now(), nullable=False),
        sa.Column("resolved_at", TZ),
        sa.Column("acked_at", TZ),
        sa.Column("acked_by", UUID),
        sa.Column("detail", postgresql.JSONB(), nullable=False,
                  server_default=sa.text("'{}'::jsonb")),
    )
    op.create_index("ix_alerts_tenant_ts", "alerts", ["tenant_id", "last_ts"])
    # не более одного активного инцидента на ключ
    op.create_index("uq_alerts_active_key", "alerts", ["dedup_key"], unique=True,
                    postgresql_where=sa.text("state = 'active'"))
    op.add_column("users", sa.Column("notification_prefs", postgresql.JSONB(),
                                     nullable=False, server_default=sa.text("'{}'::jsonb")))


def downgrade() -> None:
    op.drop_column("users", "notification_prefs")
    op.drop_table("alerts")
    op.drop_table("push_tokens")

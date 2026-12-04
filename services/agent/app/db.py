"""Postgres connection for LangGraph checkpoints (database "agent").

Phase 5: the agent signs in as agent_app with an IAM auth token (DATABASE_IAM_AUTH=true): every new pooled
connection gets a fresh token signed with the task/runtime role (rds-db:connect on agent_app only). No database
password reaches the agent. The database and user are created by the bootstrap Lambda.
Without IAM auth (local runs) DATABASE_PASSWORD or DATABASE_PASSWORD_SECRET_ARN is used.
"""

from __future__ import annotations

import os
from functools import lru_cache


def iam_auth() -> bool:
    return os.environ.get("DATABASE_IAM_AUTH", "false").lower() == "true"


def iam_token(user: str | None = None) -> str:
    import boto3

    from app.config import boto_config

    return boto3.client("rds", config=boto_config()).generate_db_auth_token(
        DBHostname=os.environ["DATABASE_HOST"], Port=int(os.environ.get("DATABASE_PORT", "5432")),
        DBUsername=user or os.environ["DATABASE_USER"])


@lru_cache
def _static_password() -> str:
    if os.environ.get("DATABASE_PASSWORD"):
        return os.environ["DATABASE_PASSWORD"]
    import boto3

    from app.config import boto_config

    return boto3.client("secretsmanager", config=boto_config()).get_secret_value(
        SecretId=os.environ["DATABASE_PASSWORD_SECRET_ARN"])["SecretString"]


def conninfo(dbname: str) -> str:
    from psycopg.conninfo import make_conninfo

    return make_conninfo(
        host=os.environ["DATABASE_HOST"],
        port=os.environ.get("DATABASE_PORT", "5432"),
        user=os.environ["DATABASE_USER"],
        password="" if iam_auth() else _static_password(),
        dbname=dbname,
        sslmode=os.environ.get("DATABASE_SSLMODE", "require"),
        connect_timeout="10",
        application_name="support-agent",
    )


def _connection_class():
    import psycopg
    from psycopg.conninfo import conninfo_to_dict, make_conninfo

    if not iam_auth():
        return psycopg.Connection

    class IamConnection(psycopg.Connection):
        """Adds a fresh IAM token (valid 15 minutes) to every new connection."""

        @classmethod
        def connect(cls, conninfo: str = "", **kwargs):
            params = conninfo_to_dict(conninfo)
            params["password"] = iam_token(params.get("user"))
            return super().connect(make_conninfo(**params), **kwargs)

    return IamConnection


def ensure_database(dbname: str) -> None:
    if iam_auth():
        return  # created by the bootstrap Lambda; agent_app has no CREATEDB
    import psycopg
    from psycopg import errors

    with psycopg.connect(conninfo(os.environ.get("DATABASE_ADMIN_DB", "postgres")), autocommit=True) as conn:
        if conn.execute("SELECT 1 FROM pg_database WHERE datname = %s", (dbname,)).fetchone():
            return
        try:
            conn.execute(f'CREATE DATABASE "{dbname}"')
        except errors.DuplicateDatabase:
            pass


def pool(dbname: str, max_size: int = 5, **kwargs):
    from psycopg_pool import ConnectionPool

    return ConnectionPool(conninfo(dbname), connection_class=_connection_class(), min_size=1, max_size=max_size,
                          kwargs=kwargs, open=True, timeout=15)

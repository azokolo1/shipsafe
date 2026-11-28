"""PostgreSQL connections.

In AWS the application has no database password: each new connection is opened
with an IAM authentication token, generated from the ECS task role and valid for
15 minutes (connecting only; an open connection is unaffected when it expires).
Local runs, CI and the migration task use a password instead.
"""

import logging
import os
from collections.abc import Callable
from typing import Any

import psycopg
from psycopg_pool import ConnectionPool

from shipsafe.config import Settings

logger = logging.getLogger("shipsafe.db")

# How long the pool keeps retrying a failed connection before giving up (psycopg_pool's
# default is 300 s, with exponential backoff between attempts).
RECONNECT_TIMEOUT_SECONDS = 60.0

# libpq's limit for ONE connection attempt: TCP, TLS and the IAM sign-in together.
CONNECT_TIMEOUT_SECONDS = 5

# How long a request waits for a pooled connection. Longer than one connection attempt
# plus the pool's first retry (backoff starts at about 1 s), so a single slow attempt does
# not fail the request. In M4D both were 5 s, and the first request after a fresh RDS
# instance failed when one attempt hit the limit.
POOL_TIMEOUT_SECONDS = 15.0


def password_provider(settings: Settings, rds_client: Any | None = None) -> Callable[[], str]:
    if settings.db_auth == "iam":
        if rds_client is None:
            import boto3

            rds_client = boto3.client("rds", region_name=settings.aws_region)

        def iam_token() -> str:
            # Signed locally with the task role's credentials: no API call, no secret.
            return rds_client.generate_db_auth_token(
                DBHostname=settings.db_host,
                Port=settings.db_port,
                DBUsername=settings.db_user,
                Region=settings.aws_region,
            )

        return iam_token

    if settings.db_auth == "password":
        if not settings.db_password:
            raise ValueError("DB_PASSWORD must be set when DB_AUTH=password")
        password = settings.db_password
        return lambda: password

    raise ValueError(f"Unknown DB_AUTH: {settings.db_auth!r}")


def connect_kwargs(settings: Settings) -> dict[str, Any]:
    if not settings.db_host:
        raise ValueError("DB_HOST must be set when DB_BACKEND=postgres")
    kwargs: dict[str, Any] = {
        "host": settings.db_host,
        "port": settings.db_port,
        "dbname": settings.db_name,
        "user": settings.db_user,
        "sslmode": settings.db_sslmode,
        "connect_timeout": CONNECT_TIMEOUT_SECONDS,
        "application_name": settings.service_name,
    }
    if settings.db_sslrootcert:
        kwargs["sslrootcert"] = settings.db_sslrootcert
    return kwargs


def connect(settings: Settings, rds_client: Any | None = None) -> psycopg.Connection:
    """One-off connection (migrations)."""
    password = password_provider(settings, rds_client)
    return psycopg.connect(**connect_kwargs(settings), password=password())


def exit_on_reconnect_failure(pool: ConnectionPool) -> None:
    """psycopg_pool calls this once it has given up reconnecting. In M4C a pool that had
    given up stayed broken until the task was replaced by hand, so exit instead: ECS starts
    a fresh task. os._exit because this runs on a pool thread, where sys.exit would only
    end that thread."""
    logger.critical(
        "database pool could not reconnect; exiting so ECS replaces the task",
        extra={"event": "db_pool_failed"},
    )
    os._exit(3)


def build_pool(settings: Settings, rds_client: Any | None = None) -> ConnectionPool:
    """Small pool for the API and worker.

    - min_size=0: no connection is opened at start-up. Services may start before the
      migration task has created the shipsafe_app role (M4C); a lazy pool has nothing to
      fail until a request or job actually needs the database.
    - kwargs is a callable, so every new connection gets a fresh IAM token.
    - Connections are recycled within 10 minutes; an unrecoverable pool exits the process.
    """
    password = password_provider(settings, rds_client)
    base = connect_kwargs(settings)
    return ConnectionPool(
        kwargs=lambda: {**base, "password": password()},
        min_size=0,
        max_size=4,
        max_lifetime=600,
        timeout=POOL_TIMEOUT_SECONDS,
        reconnect_timeout=RECONNECT_TIMEOUT_SECONDS,
        reconnect_failed=exit_on_reconnect_failure,
        open=True,
        name=settings.service_name,
    )

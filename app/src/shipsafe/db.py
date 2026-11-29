"""PostgreSQL connections.

In AWS the application has no database password: each new connection is opened
with an IAM authentication token, generated from the ECS task role and valid for
15 minutes (connecting only; an open connection is unaffected when it expires).
Local runs, CI and the migration task use a password instead.
"""

import logging
import os
import time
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
# 5 s in M4D and M5; in M6C a new API task's first two attempts both hit it and the third
# succeeded (14.9 s in total). 10 s lets a slow first attempt finish, so its real duration
# shows up in the db_connect log events instead of a timeout.
CONNECT_TIMEOUT_SECONDS = 10

# How long a request waits for a pooled connection: two full attempts plus the pool's
# backoff, so one slow attempt never fails the request. M4D: 5 s (a 500); M5: 15 s (M6C's
# first request on a new task succeeded 0.15 s before this limit).
POOL_TIMEOUT_SECONDS = 25.0


class TimedConnection(psycopg.Connection):
    """A connection that logs how long opening it took, and whether it worked
    (event db_connect). Evidence for the slow first connection on new tasks (M6C)."""

    @classmethod
    def connect(cls, conninfo: str = "", **kwargs: Any) -> "TimedConnection":
        start = time.perf_counter()
        try:
            conn = super().connect(conninfo, **kwargs)
        except Exception as exc:
            logger.warning(
                "database connection attempt failed",
                extra={
                    "event": "db_connect",
                    "outcome": "error",
                    "duration_ms": round((time.perf_counter() - start) * 1000, 1),
                    "error": f"{type(exc).__name__}: {exc}"[:200],
                },
            )
            raise
        logger.info(
            "database connection opened",
            extra={
                "event": "db_connect",
                "outcome": "ok",
                "duration_ms": round((time.perf_counter() - start) * 1000, 1),
            },
        )
        return conn


def password_provider(settings: Settings, rds_client: Any | None = None) -> Callable[[], str]:
    if settings.db_auth == "iam":
        if rds_client is None:
            import boto3

            rds_client = boto3.client("rds", region_name=settings.aws_region)

        def iam_token() -> str:
            # Signed locally with the task role's credentials: no API call, no secret.
            # (The first call also fetches the role's credentials from the ECS agent.)
            start = time.perf_counter()
            token = rds_client.generate_db_auth_token(
                DBHostname=settings.db_host,
                Port=settings.db_port,
                DBUsername=settings.db_user,
                Region=settings.aws_region,
            )
            logger.info(
                "database IAM token generated",
                extra={
                    "event": "db_iam_token",
                    "duration_ms": round((time.perf_counter() - start) * 1000, 1),
                },
            )
            return token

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
    - TimedConnection logs each connection attempt's duration and outcome.
    - Connections are recycled within 10 minutes; an unrecoverable pool exits the process.
    """
    password = password_provider(settings, rds_client)
    base = connect_kwargs(settings)
    return ConnectionPool(
        connection_class=TimedConnection,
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

import psycopg
import pytest

import shipsafe.db as db
from shipsafe.config import Settings
from shipsafe.db import connect_kwargs, password_provider


def settings(**overrides) -> Settings:
    base = dict(
        service_name="shipsafe-test",
        version="test-sha",
        queue_backend="memory",
        queue_url=None,
        log_level="INFO",
        db_backend="postgres",
        db_host="db.example.internal",
    )
    base.update(overrides)
    return Settings(**base)


class FakeRds:
    def __init__(self) -> None:
        self.calls: list[dict] = []

    def generate_db_auth_token(self, **kwargs) -> str:
        self.calls.append(kwargs)
        return f"token-{len(self.calls)}"


def test_iam_auth_generates_a_fresh_token_per_connection():
    rds = FakeRds()
    provider = password_provider(settings(), rds_client=rds)
    assert provider() == "token-1"
    assert provider() == "token-2"
    assert rds.calls[0] == {
        "DBHostname": "db.example.internal",
        "Port": 5432,
        "DBUsername": "shipsafe_app",
        "Region": "eu-west-2",
    }


def test_password_auth_requires_a_password():
    with pytest.raises(ValueError, match="DB_PASSWORD"):
        password_provider(settings(db_auth="password"))


def test_unknown_auth_mode_is_rejected():
    with pytest.raises(ValueError, match="DB_AUTH"):
        password_provider(settings(db_auth="none"))


def test_tls_is_verified_by_default():
    kwargs = connect_kwargs(settings(db_sslrootcert="/app/certs/rds-ca-bundle.pem"))
    assert kwargs["sslmode"] == "verify-full"
    assert kwargs["sslrootcert"] == "/app/certs/rds-ca-bundle.pem"
    assert "password" not in kwargs


def test_host_is_required():
    with pytest.raises(ValueError, match="DB_HOST"):
        connect_kwargs(settings(db_host=None))


def test_pool_is_lazy_and_exits_when_it_gives_up(monkeypatch):
    captured: dict = {}

    class FakePool:
        def __init__(self, **kwargs):
            captured.update(kwargs)

    monkeypatch.setattr(db, "ConnectionPool", FakePool)
    rds = FakeRds()
    db.build_pool(settings(), rds_client=rds)
    assert captured["min_size"] == 0  # nothing to fail before migrations have run
    assert captured["connection_class"] is db.TimedConnection
    # A request must be able to outlast one slow connection attempt plus a retry.
    assert captured["timeout"] > 2 * db.CONNECT_TIMEOUT_SECONDS
    assert captured["reconnect_timeout"] == db.RECONNECT_TIMEOUT_SECONDS
    assert captured["reconnect_failed"] is db.exit_on_reconnect_failure
    captured["kwargs"]()
    captured["kwargs"]()
    assert len(rds.calls) == 2  # a fresh IAM token for every new connection


def test_exit_on_reconnect_failure_logs_and_exits(monkeypatch, caplog):
    codes: list[int] = []
    monkeypatch.setattr(db.os, "_exit", codes.append)
    with caplog.at_level("CRITICAL", logger="shipsafe.db"):
        db.exit_on_reconnect_failure(pool=None)
    assert codes == [3]
    assert any(getattr(r, "event", None) == "db_pool_failed" for r in caplog.records)


def _events(caplog, name):
    return [r for r in caplog.records if getattr(r, "event", None) == name]


def test_timed_connection_logs_a_successful_attempt(monkeypatch, caplog):
    sentinel = object()
    monkeypatch.setattr(
        psycopg.Connection, "connect", classmethod(lambda cls, conninfo="", **kw: sentinel)
    )
    with caplog.at_level("INFO", logger="shipsafe.db"):
        assert db.TimedConnection.connect("host=x") is sentinel
    [record] = _events(caplog, "db_connect")
    assert record.outcome == "ok"
    assert record.duration_ms >= 0


def test_timed_connection_logs_a_failed_attempt_and_reraises(monkeypatch, caplog):
    def fail(cls, conninfo="", **kw):
        raise psycopg.OperationalError("connection timeout expired")

    monkeypatch.setattr(psycopg.Connection, "connect", classmethod(fail))
    with caplog.at_level("INFO", logger="shipsafe.db"), pytest.raises(psycopg.OperationalError):
        db.TimedConnection.connect("host=x")
    [record] = _events(caplog, "db_connect")
    assert record.outcome == "error"
    assert "connection timeout expired" in record.error


def test_iam_token_generation_is_timed(caplog):
    provider = password_provider(settings(), rds_client=FakeRds())
    with caplog.at_level("INFO", logger="shipsafe.db"):
        provider()
    [record] = _events(caplog, "db_iam_token")
    assert record.duration_ms >= 0

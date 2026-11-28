"""The API answers 503 with Retry-After, not 500, when the database is unavailable."""

import psycopg
import pytest
from fastapi.testclient import TestClient
from psycopg_pool import PoolTimeout

from shipsafe.api import RETRY_AFTER_SECONDS, create_app
from shipsafe.config import Settings
from shipsafe.queue import InMemoryQueue


class UnavailableStore:
    """Every call fails the way PostgresStore does when no connection can be had."""

    def __init__(self, exc: Exception) -> None:
        self.exc = exc

    def create(self, job_id, payload):
        raise self.exc

    def get(self, job_id):
        raise self.exc

    def start(self, job_id):
        raise self.exc

    def complete(self, job_id, result):
        raise self.exc

    def fail(self, job_id, error):
        raise self.exc


def make_client(exc: Exception) -> tuple[TestClient, InMemoryQueue]:
    queue = InMemoryQueue()
    settings = Settings(
        service_name="shipsafe-test",
        version="test-sha",
        queue_backend="memory",
        queue_url=None,
        log_level="INFO",
    )
    app = create_app(settings=settings, queue=queue, store=UnavailableStore(exc))
    return TestClient(app, raise_server_exceptions=False), queue


ERRORS = [
    PoolTimeout("couldn't get a connection after 15.00 sec"),
    psycopg.OperationalError("connection timeout expired"),
]


@pytest.mark.parametrize("exc", ERRORS, ids=["pool-timeout", "operational-error"])
def test_submit_job_returns_503_and_enqueues_nothing(exc):
    client, queue = make_client(exc)
    response = client.post("/jobs", json={"payload": {"op": "echo"}})
    assert response.status_code == 503
    assert response.headers["retry-after"] == RETRY_AFTER_SECONDS
    assert response.json() == {"detail": "database unavailable, retry shortly"}
    assert len(queue) == 0  # no record, so no message: the worker never sees an unknown job


@pytest.mark.parametrize("exc", ERRORS, ids=["pool-timeout", "operational-error"])
def test_get_job_returns_503(exc):
    client, _ = make_client(exc)
    response = client.get("/jobs/2b069e47-9d99-46d8-8a26-9ec289fe0033")
    assert response.status_code == 503
    assert response.headers["retry-after"] == RETRY_AFTER_SECONDS


def test_health_endpoints_do_not_need_the_database():
    client, _ = make_client(PoolTimeout("down"))
    for path in ("/healthz", "/readyz", "/version"):
        assert client.get(path).status_code == 200, path

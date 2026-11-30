"""Fault injection (ADR-0008): off by default, bounded, and only POST /jobs is affected."""

import random

import pytest
from fastapi.testclient import TestClient

from shipsafe.api import create_app
from shipsafe.config import Settings
from shipsafe.queue import InMemoryQueue
from shipsafe.store import InMemoryStore


def make_client(rate: float, rng: random.Random | None = None):
    queue, store = InMemoryQueue(), InMemoryStore()
    settings = Settings(
        service_name="shipsafe-test",
        version="test-sha",
        queue_backend="memory",
        queue_url=None,
        log_level="INFO",
        fault_jobs_5xx_rate=rate,
    )
    app = create_app(settings=settings, queue=queue, store=store, fault_rng=rng)
    return TestClient(app, raise_server_exceptions=False), queue


def post_job(client):
    return client.post("/jobs", json={"payload": {"op": "echo"}})


def test_off_by_default(monkeypatch):
    monkeypatch.delenv("FAULT_JOBS_5XX_RATE", raising=False)
    assert Settings.from_env().fault_jobs_5xx_rate == 0.0


def test_read_from_the_environment(monkeypatch):
    monkeypatch.setenv("FAULT_JOBS_5XX_RATE", "0.25")
    assert Settings.from_env().fault_jobs_5xx_rate == 0.25


@pytest.mark.parametrize("bad", [-0.1, 1.5])
def test_out_of_range_rates_are_rejected(bad):
    with pytest.raises(ValueError, match="FAULT_JOBS_5XX_RATE"):
        make_client(bad)


def test_rate_zero_never_faults():
    client, queue = make_client(0.0)
    codes = [post_job(client).status_code for _ in range(50)]
    assert codes == [202] * 50
    assert len(queue) == 50


def test_rate_one_always_faults_and_writes_nothing():
    client, queue = make_client(1.0)
    response = post_job(client)
    assert response.status_code == 500
    assert response.json() == {"detail": "injected fault (FAULT_JOBS_5XX_RATE)"}
    assert len(queue) == 0  # no record, no message


def test_partial_rate_faults_some_requests():
    client, _ = make_client(0.5, rng=random.Random(7))  # noqa: S311 - deterministic test
    codes = [post_job(client).status_code for _ in range(200)]
    assert 60 < codes.count(500) < 140
    assert set(codes) == {202, 500}


def test_health_endpoints_stay_healthy_while_faulting():
    client, _ = make_client(1.0)
    for path in ("/healthz", "/readyz", "/version"):
        assert client.get(path).status_code == 200, path

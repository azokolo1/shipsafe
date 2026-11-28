# syntax=docker/dockerfile:1@sha256:572cebbc2b15e6f84c077742952674889cb63cd5e9b80abdffcbe587b6f19183

# ---- Build stage: install locked dependencies into a virtualenv ----
FROM python:3.12-slim@sha256:191083cdf6c7bda8c76158983163ead5d5cf7b77cf3033e805bb0f5296f51b4b AS builder
COPY --from=ghcr.io/astral-sh/uv:0.13.1@sha256:4a1f3666816dafadd20ceb71eac9a7d56d7ef30279f7d64048519ab901ada336 /uv /bin/uv
ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/app/.venv
WORKDIR /app

# Dependencies first: this layer is cached until uv.lock changes
COPY pyproject.toml uv.lock ./
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --locked --no-dev --no-install-project

# Then the application itself, installed non-editable (no source needed at runtime)
COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --locked --no-dev --no-editable

# ---- Runtime stage: no uv, no source, no build tools ----
FROM python:3.12-slim@sha256:191083cdf6c7bda8c76158983163ead5d5cf7b77cf3033e805bb0f5296f51b4b AS runtime
# TEMPORARY (2026-11-28): CVE-2026-124851 (HIGH). libzstd1 is fixed in 1.5.7+dfsg-1+deb13u1,
# but python:3.12-slim (Debian 13.8) still ships 1.5.7+dfsg-1. Exact version on purpose: the build
# fails if Debian replaces it. Remove this block once the base image includes the fix.
RUN apt-get update \
 && apt-get install -y --no-install-recommends --only-upgrade libzstd1=1.5.7+dfsg-1+deb13u1 \
 && rm -rf /var/lib/apt/lists/*
ARG APP_VERSION=dev
LABEL org.opencontainers.image.title="shipsafe" \
      org.opencontainers.image.source="https://github.com/azokolo1/shipsafe" \
      org.opencontainers.image.revision="${APP_VERSION}"

RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app \
 && python -m pip uninstall --yes pip

WORKDIR /app
# Owned by root, run as app: the process cannot modify its own code
COPY --from=builder /app/.venv /app/.venv
# Amazon RDS CA bundle (eu-west-2) so the app can verify the database's TLS certificate.
COPY certs/rds-ca-eu-west-2-bundle.pem /app/certs/rds-ca-eu-west-2-bundle.pem

ENV PATH="/app/.venv/bin:${PATH}" \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    APP_VERSION=${APP_VERSION}

USER 10001:10001
EXPOSE 8080

# Local use only - ECS uses the healthCheck in the task definition instead
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python", "-c", "import sys, urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/healthz', timeout=2).status == 200 else 1)"]

# Exec form: Python is PID 1 and receives SIGTERM directly (graceful shutdown)
CMD ["uvicorn", "shipsafe.api:create_app", "--factory", "--host", "0.0.0.0", "--port", "8080"]

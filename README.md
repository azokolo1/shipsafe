# ShipSafe

A production-style AWS ECS Fargate delivery platform: secure CI/CD with GitHub OIDC, automatic failure detection and rollback, progressive delivery, SLO-based observability and cost controls. Built in public, milestone by milestone.

> Portfolio project, not a commercial production workload.

![ShipSafe production-reference architecture](docs/architecture/shipsafe-prod-reference.png)

## Status

- [x] Architecture design
- [ ] M1: Secure foundations (remote state, budgets, OIDC)

## M2: Application, container and CI gates

- FastAPI API and SQS-style worker: 11 tests, structured JSON logs, graceful SIGTERM shutdown.
- Hardened image: 489 MB to 75.1 MB, CRITICAL findings 17 to 0, non-root (UID 10001), read-only root filesystem. See [image hardening](docs/evidence/m2/image-hardening.md).
- `main` is protected by a ruleset with no bypass. One required check (`ci-ok`) aggregates lint, tests, IaC checks, secret scanning and a Trivy image gate. See [CI/CD](docs/ci-cd.md) and [ADR-0003](docs/adr/0003-ci-gating-policy.md).
- Five gate tests (direct push, failing test, fake secret, vulnerable dependency, missing CI) were all blocked. See [evidence](docs/evidence/m2/gate-tests.md).

## M3: Network, edge and ECS

- **Three Terraform stacks with different lifetimes:** `bootstrap` (state, identity, budget), `foundation` (delegated DNS zone, ACM certificate, ECR; about $0.51/month), and `platform` (VPC, NAT, ALB, ECS), which is **destroyed after every working session** to stay inside a $40/month budget. See [ADR-0004](docs/adr/0004-egress-and-environment-lifecycle.md) and the [session runbook](docs/runbooks/platform-session.md).
- **HTTPS** on `shipsafe.regopsintelligence.com`: subdomain delegated across AWS accounts, DNS-validated ACM certificate, ALB with TLS 1.3/1.2 and an HTTP-to-HTTPS redirect.
- **ECS Fargate** service: 2 tasks across 2 AZs in private subnets with no public IPs, read-only root filesystem, all Linux capabilities dropped, non-root user, image deployed **by digest**, least-privilege execution role.
- **Measured under continuous traffic:** a rolling deploy served 890/890 requests successfully, with old and new versions side by side for 35.6 s; after one of two tasks was stopped, 118/118 requests succeeded until the replacement registered. See [M3 evidence](docs/evidence/m3/).

The URL only answers while a working session is running; the platform is torn down afterwards.

## Milestone 4: asynchronous jobs and an ephemeral data tier

The API no longer does all its work inside the request. `POST /jobs` records the job in PostgreSQL, puts a message carrying only the job ID on an SQS queue, and returns `202`. A separate worker service processes the job and records the outcome.

```mermaid
flowchart LR
    C[Client] -->|POST /jobs| API[API service<br/>2 tasks, 2 AZs]
    API -->|1. insert job| DB[(RDS PostgreSQL 17<br/>IAM auth, TLS verify-full)]
    API -->|2. send job_id| Q[SQS jobs queue<br/>visibility 120 s]
    Q --> W[Worker service<br/>1 task]
    W -->|record outcome| DB
    Q -->|after 3 failed receives| DLQ[Dead-letter queue<br/>14 days]
    M[Migration task<br/>aws ecs run-task] -->|schema + app role| DB
```

### Design decisions ([ADR-0005](docs/adr/0005-data-tier-lifecycle-and-db-auth.md))

- **The database is the source of truth; the message carries only `job_id`.** If enqueueing fails, the record says so and the API answers `503`.
- **At-least-once processing.** The worker deletes a message only after recording the outcome, and skips jobs already `done`, so a redelivery is harmless.
- **Poison messages go to a dead-letter queue** after 3 receives (`maxReceiveCount` 3).
- **No database password in the application.** The API and worker sign in with **IAM authentication tokens** from their task roles, over TLS with `verify-full` against the RDS CA bundle baked into the image. The RDS-managed master secret is readable only by the **migration task's** execution role.
- **Ephemeral data tier.** RDS is created and destroyed with every session, with no backups and no final snapshot. This is a portfolio environment, not a production workload; ADR-0005 lists what production would do differently (Multi-AZ, backups and PITR, deletion protection, and more).
- **Readiness stays shallow.** A database check in `/readyz` would turn a database outage into every task failing its health check and being replaced.
- **Per-role security groups and IAM** for the API, the worker and the migration task.

### What the verification sessions showed

Evidence: [4c-session.md](docs/evidence/m4/4c-session.md), [4d-verification.md](docs/evidence/m4/4d-verification.md). Session routine: [platform-session runbook](docs/runbooks/platform-session.md).

| Measured (2026-11-28) | Result |
|---|---|
| Apply, empty stack (66 resources) | 7m09s and 7m14s; RDS creation about 6m20s of that |
| Destroy | 4m39s; state empty; 11 of 11 leftover checks clean |
| Poison message | attempts 120 s apart (the visibility timeout); in the dead-letter queue at 362 s with `ApproximateReceiveCount` 4 |
| Session cost | about $0.17 per hour while the platform is up |

### What went wrong, and what changed

1. **Services started before the schema existed.** In M4C the worker's connection pool failed authentication (the migration had not yet created the app's role), retried for 300 s, gave up and stayed broken until a forced redeployment. **Fix:** a lazy pool (`min_size=0`) that gives up after 60 s and exits so ECS replaces the task, plus a runbook that migrates straight after apply. **Verified in M4D:** the services ran about 4 minutes before the migration with no task replaced.
2. **The first request after a fresh instance returned a 500.** One connection attempt hit libpq's 5 s `connect_timeout`, and the pool's request timeout was also 5 s, so there was no time for a retry. The pool recovered by itself, but the client saw an unhandled error. **Fix:** the pool waits 15 s, and the API maps database timeouts to **`503` with `Retry-After`**. Covered by unit tests; the live check is scheduled for the next session. Why that one attempt was slow was not established.
3. **"Missing" ECR scans were a wrong check.** AWS-native basic scanning leaves `imageScanStatus` empty in `DescribeImages`; the results are in `DescribeImageScanFindings`, which showed every pushed image had been scanned on push.

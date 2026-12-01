# ShipSafe

A production-style AWS ECS Fargate delivery platform: secure CI/CD with GitHub OIDC, automatic failure detection and rollback, progressive delivery, SLO-based observability and cost controls. Built in public, milestone by milestone.

> Portfolio project, not a commercial production workload.

![ShipSafe production-reference architecture](docs/architecture/shipsafe-prod-reference.png)

## Status

- [x] Architecture design
- [x] M1: Secure foundations (remote state, budgets, OIDC)
- [x] M2: Application, container and CI gates
- [x] M3: Network, edge and ECS
- [x] M4: Asynchronous jobs and an ephemeral data tier
- [x] M5: Continuous delivery (two live checks carried into the next session; see below)
- [x] M6: Observability and SLOs
- [x] M7: Progressive delivery (canary with alarm-based rollback; the pre-traffic test hook is deferred)
- [ ] M8 onwards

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

## Milestone 5: continuous delivery

A merge to `main` now becomes a scanned, signed and recorded release automatically, and is deployed only after an approval. Design: [ADR-0006](docs/adr/0006-continuous-delivery.md); pipeline: [CI/CD](docs/ci-cd.md); evidence: [M5](docs/evidence/m5/).

```mermaid
flowchart LR
  M[merge to main] --> G[CI gates<br/>ci-ok]
  G --> R[release<br/>build, Trivy, SBOM, push,<br/>attest, verify, record]
  R --> D{deploy-gate<br/>platform up?}
  D -->|no| N[recorded, not deployed]
  D -->|yes, attestations verified| A[/your approval/]
  A --> X[deploy<br/>migrate, roll out,<br/>verify, smoke test]
```

### Design

- **Three OIDC roles, each able to do one job.** `plan` is read-only. `release` can push to the `shipsafe` repository and write one SSM parameter, from `main` only. `deploy` can roll the two ShipSafe services and run only the migration task, and **only a job in the approved `platform` environment can assume it**. A compromised build step can publish an image but can't put it into service. `oidc-check` proves allowed and refused actions for every role.
- **Supply chain.** Every release gets SLSA build provenance and a CycloneDX SBOM as Sigstore-signed GitHub attestations. The digest is recorded only after `gh attestation verify` checks repository, workflow, branch, commit and a GitHub-hosted runner, and the deploy gate verifies again before asking for approval.
- **Release always, deploy only when the platform is up.** The platform is destroyed between sessions, so most merges are "recorded, not deployed", and the next `terraform apply` starts on them: no image tag in `terraform.tfvars`.
- **CI rolls the services; Terraform builds the platform.** Terraform ignores `task_definition` on the services, so it never rolls back a CI deploy.
- **Migrations run first and must be backwards-compatible** (expand, then contract), because old tasks keep serving against the new schema during a rollout.
- **A rollback isn't a success.** After the rollout, the deploy job requires the new revision to be PRIMARY and COMPLETED: a circuit-breaker rollback also ends "stable", on the old revision.

### What the live session showed (2026-11-28)

| Measured | Result |
|---|---|
| Fresh apply | 68 resources in 9m34s, started on the latest release with no `tfvars` edit |
| Pipeline deploy of a real merge | migration on a new revision, then API and worker rolled; **1,748 of 1,748 requests returned 200** during the rollout, with old and new versions serving side by side |
| Deliberately broken API revision (container exits at once) | circuit breaker stopped it after 3 failed tasks and **rolled back automatically in 3m54s**; the old tasks kept serving (**336 of 336 logged requests returned 200**) |
| Role scoping | the deploy role was refused `ecs:RunTask` for the API and worker families |
| Teardown | 68 destroyed in 5m19s; pipeline-registered revisions deregistered; 13 leftover checks clean |

### What went wrong, and what changed

1. **The first pipeline deploy was marked failed although it succeeded.** The script checked the worker's rollout state once, immediately after ECS reported the service stable, and saw `IN_PROGRESS`; it became `COMPLETED` shortly after. **Fix:** wait up to 300 s for a verdict, failing at once on `FAILED` or a rollback. Tested against stubbed responses; the next live deploy confirms it.
2. **Probes that proved nothing.** `run-task` refusal probes failed with `TaskDefinition not found` while the platform was down, before any IAM decision. They now run only while the platform is up, where they showed real refusals.
3. **Not done yet:** the live check that a database restart produces `503` rather than `500` (M4D) ran out of session time. It's first on the list for the next session.

## Milestone 6: observability

The checks done by hand in earlier milestones (a `curl` loop counting 200s, grepping logs, reading queue depth) are now alarms, a dashboard and an SLO, and a failure reaches a person by email. Design: [ADR-0007](docs/adr/0007-observability.md); evidence: [M6](docs/evidence/m6/).

### Design

- **Ephemeral alarms, persistent alert route.** 10 alarms, 3 log metric filters and a dashboard live in `infra/platform` and are destroyed with it; the SNS topic, email subscription, Cost Anomaly Detection and an EventBridge rule live in `infra/bootstrap`.
- **Alarms:** ALB 5xx, p95 latency, healthy targets, DLQ not empty, oldest job age, `db_pool_failed` and `db_unavailable` (from the app's JSON logs), RDS CPU and storage, and an **availability SLO fast-burn alarm** (99.5% target; fires at a 7.2% error rate over 5 minutes, about 14× the sustainable burn).
- **Emails that mean something.** ALARM emails come straight from CloudWatch. Recovery emails come from an EventBridge rule that matches only ALARM → OK, because CloudWatch's own OK action also fires when a new alarm first gets data, which sent 10 pointless emails per apply.
- **The pipeline checks the alarms.** After a rollout, `deploy-verify` (read-only role) waits 4 minutes and fails if any of the 10 alarms is in ALARM, or if they don't all exist.
- **Cost:** effectively nothing. Everything persistent is free; the ephemeral parts exist for about an hour per session.

### What the live sessions showed (2026-11-29)

| Measured | Result |
|---|---|
| Poison message | DLQ alarm email 2.5 minutes after the first datapoint; recovery email after the queue was emptied |
| Database restart | **503 rather than 500** in both sessions (2 of 115 and 2 of 111 requests), with **`Retry-After: 5`** captured live in the second; ALARM email, then the rule's "RECOVERED" email six minutes later |
| Pipeline deploy | first fully green run: migration, rollout, smoke test, then `deploy-verify` with all 10 alarms OK |
| Rollouts under traffic | 4,235 of 4,235 and 1,669 of 1,670 requests returned 200 (the one failure was before the rollout began; cause unknown) |

### What went wrong, and what changed

1. **Alert noise:** 10 OK emails at every apply. The alarms now have no OK action, and recoveries come from the ALARM → OK EventBridge rule, proven live by its "RECOVERED" email.
2. **The smoke test timed out before the API did.** It allowed 10 s; the API waits up to 15 s for a database connection. It now allows 40 s and retries once.
3. **An intermittent slow first database connection** (5.8 s measured, 2 consecutive timeouts in another session). IAM token generation takes under 1 ms, so the delay is in the connection itself. Root cause not established; a 10 s connect limit, a 25 s pool wait and per-attempt timing logs contain it. Diagnosis continues in M10.
4. **A terminal closed mid-destroy** left the state lock held and an orphaned provider process. Recovered by proving nothing was still running (no process, lock file present, state unchanged for 30 s) before force-unlocking; the runbook now has the procedure.

## Milestone 7: progressive delivery

The API no longer replaces all its tasks at once. A new version gets 10% of real traffic for 5 minutes, then all of it, then a 5-minute bake; if its errors cross a threshold at any point, ECS sends traffic back to the old version on its own. Design: [ADR-0008](docs/adr/0008-progressive-delivery.md); evidence: [M7](docs/evidence/m7/).

### Design

- **Native ECS canary deployments** (`strategy = "CANARY"`): two target groups and a production listener rule whose weights ECS shifts, using an ECS infrastructure role with the AWS-managed load-balancer policy. Terraform ignores the weights and the service's load-balancer block, which ECS changes on every deploy. The worker, which serves no traffic, stays a rolling deploy.
- **Rollback alarms per target group.** At 10% of traffic a canary's errors are diluted tenfold in load-balancer totals, so each target group has its own 5xx and p95 alarm, and ECS rolls back if any is in ALARM during the canary or the bake. The circuit breaker still handles tasks that never start.
- **A deliberate fault, off by default.** `FAULT_JOBS_5XX_RATE` makes a share of `POST /jobs` requests fail. It is never set in Terraform or the pipeline, only in a revision registered by hand for a test.
- **The pipeline cannot inherit a test revision.** `deploy.sh` builds each new revision from the one the service is running (after a rollback, the good one, not the family's latest) and strips any `FAULT_*` variable. It polls for ECS's verdict instead of a waiter that gives up after 10 minutes.

### What the live session showed (2026-12-01)

| Measured | Result |
|---|---|
| Faulty canary (`FAULT_JOBS_5XX_RATE=0.5`) | ECS recorded `ROLLBACK_SUCCESSFUL`, "rolled back because of one or more active alarms", 13 s after the canary target group's 5xx alarm fired. 24 of 399 `POST` requests failed in a 3m44s window; no `GET` failed |
| Good canary through the pipeline | 10% → 100% → bake → `COMPLETED` in 782 s; **2,352 of 2,352 `GET` and 2,270 of 2,270 `POST` requests succeeded**; `deploy-verify` 14 of 14 alarms OK |
| Inheritance guard | with the faulty revision as the family's latest, the pipeline built `shipsafe-api:15 (from shipsafe-api:13)`, with no `FAULT_*` variable |

### What went wrong, and what changed

1. **ECS moved production to the alternate target group when it created the service**, so the alarms named "primary" and "alternate" pointed the wrong way round. Alarming on both groups is what caught the fault; the alarms are now named after their target groups.
2. **Detection dominates the exposure window:** about 3m24s from the first error to the alarm (per-minute ALB metrics), 13 s from the alarm to the rollback. A pre-traffic test (deferred) is the way to catch a failure before any user sees it.
3. **The session's watch script matched no listener rule:** `Priority` is a string in the ELB API, and the query compared it with a number, so the traffic split during the fault test went unrecorded. Fixed in the runbook.
4. **A release failed on a transient download error** (HTTP 618 fetching the pinned Trivy binary). Diagnosed from the failed job's log, fixed by re-running only that job, then hardened: tool downloads now retry, and their checksums are still verified.

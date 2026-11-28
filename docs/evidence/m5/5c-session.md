# M5C live session (2026-11-28)

Purpose: prove the M5 delivery pipeline against the real platform. All times UTC. Platform up from 19:41:24 (apply start) to about 20:34:48 (destroy end), about 53 minutes: one billable hour of ALB, NAT gateway and RDS.

## Summary

| Check | Result |
|---|---|
| Fresh apply starts on the latest release, with no `tfvars` edit | ✅ 68 added in 9m34s (574 s); running `75bc34d`, the digest recorded by the release job (`sha256:869f94b2…`) |
| Platform publishes what the deploy role needs | ✅ `/shipsafe/platform/private-subnet-ids` (2 subnets) and `/shipsafe/platform/migrate-security-group-id` |
| `run-task` refusals, now that the task definitions exist | ✅ deploy role: `run-task` for `shipsafe-api` and `shipsafe-worker` **denied**; all probes as expected (oidc-check run 46183419423) |
| A merge deployed through the pipeline | ✅ deployed and serving; ⚠️ job marked failed by a defect in the final check (below) |
| Zero-downtime rollout under traffic | ✅ 1,748 of 1,748 requests returned 200 |
| Circuit-breaker rollback of a broken release | ✅ rolled back automatically in about 4 minutes; 336 of 336 logged requests returned 200 |
| 503 during a database restart | ⏸ not run: out of time; moved to the next session |
| Teardown | ✅ 68 destroyed in 5m19s; state empty; 4 pipeline/manual revisions deregistered; leftover checks below |

## 1. Up

- `terraform apply`: 68 resources in 574 s. NAT gateway 1m51s, ALB 2m19s, RDS 6m19s, API service 1m24s, worker service 3m04s.
- Migration task (manual, per runbook): exit code 0.
- `/version` → `{"service":"shipsafe-api","version":"75bc34d"}`.

## 2. Role probes with the platform up

In M5A, `run-task` refusal probes were inconclusive: with no task definitions, ECS answered `ClientException: TaskDefinition not found` before any IAM decision. With the platform up, the deploy role was refused `ecs:RunTask` for the API and worker families (it may run only `shipsafe-migrate`, only in the `shipsafe` cluster).

## 3. Deploy through the pipeline: PR #34 → `9860b82`

CI run 46184001199 on `main`:

| Time | Event |
|---|---|
| 20:01:59 / 20:02:04 | release job: provenance and SBOM attestations verified; digest `sha256:bb35a577…` recorded |
| 20:02:24 | `deploy-gate`: cluster `ACTIVE`; attestations verified again (20:02:33, 20:02:37) |
| (approval) | approved in the `platform` environment |
| 20:03:15 | `deploying 9860b82` |
| 20:03:17 | registered `shipsafe-migrate:4`; migration task `f432348f…` ran before any rollout |
| 20:04:14 | registered `shipsafe-api:7` and `shipsafe-worker:4`; both services updated |
| 20:07:54 | `aws ecs wait services-stable` returned after 218 s |
| 20:07:55 | `shipsafe-api: shipsafe-api:7 COMPLETED` |
| 20:07:56 | `shipsafe-worker: shipsafe-worker:4 IN_PROGRESS` → job failed: `shipsafe-worker rollout state is IN_PROGRESS` |

**Outcome:** the release was deployed. `/version` returned `9860b82`, and at about 20:28 the worker's PRIMARY deployment was `shipsafe-worker:4`, `COMPLETED`, 1 running.

**Defect (in the pipeline, not the deploy):** the script checked `rolloutState` once, immediately after the `services-stable` waiter returned. The waiter can return before ECS marks the rollout COMPLETED. **Fix:** wait (up to 300 s) for a verdict; COMPLETED passes, FAILED or a different PRIMARY revision fails at once. Tested locally against stubbed responses for completed, rolled-back and failed cases; to be confirmed on the next live deploy.

### Traffic during the deploy

`GET /version` every 0.5 s through the ALB: **1,748 requests, 1,748 × HTTP 200, no errors.** 1,052 consecutive responses from `75bc34d`, then 66 responses alternating between `75bc34d` and `9860b82` (old and new tasks both registered and serving), then 629 from `9860b82`.

## 4. Deliberately broken release: circuit-breaker rollback

A revision of the API whose container exits immediately (`sys.exit(1)`) was registered as `shipsafe-api:8` and deployed **with admin credentials**, so nothing broken was merged to `main`. The API service has `deployment_minimum_healthy_percent = 100` and the circuit breaker with rollback.

| Time | Deployment state |
|---|---|
| 20:23:57 | `update-service` to `:8` |
| 20:23:59–20:25:18 | `:8` PRIMARY, IN_PROGRESS, running 0; `:7` ACTIVE, running 2 |
| 20:25:34 / 20:25:50 / 20:26:52 | `:8` failed tasks: 1 / 2 / 3 |
| 20:26:52 | events: `deployment failed: tasks failed to start`; `rolling back to deployment ecs-svc/6484564846790126237` |
| 20:27:08 | `:7` PRIMARY again; `:8` FAILED, then DRAINING |
| 20:27:51 | `deployment completed`; `has reached a steady state` |

- **Time from bad deploy to recovery:** about 3m54s. **The broken revision never ran a healthy task.**
- CloudWatch: 4 log events containing `deliberately broken`: the container really started and exited.
- Traffic: **336 of 336 logged requests returned 200**, all from `9860b82`. Coverage: 20:23:47–20:25:12 and about 20:26 to 20:28:04. The log was stopped and restarted in between, so roughly a minute of the test is not covered by it.

## 5. Session problem: invalid credentials in one shell

The first attempt at steps 5 and 6 (20:09–20:13) failed on every AWS call with `UnrecognizedClientException` / `InvalidClientTokenId: The security token included in the request is invalid`. Nothing was changed: no revision registered, no service updated, no reboot. The 29 `POST /jobs` sent in that window all returned 202 (no reboot had happened). After resetting the shell's AWS credentials to the SSO profile, the commands worked.

## 6. Down

- Destroy: 68 destroyed in 319 s (5m19s). NAT gateway 1m18s, worker service 1m54s, API service 3m22s, RDS 1m47s. `terraform state list`: 0.
- Revisions created outside Terraform, deregistered: `shipsafe-api:7`, `shipsafe-api:8`, `shipsafe-worker:4`, `shipsafe-migrate:4`.

### Leftover checks (output appended verbatim)

Run after the destroy and deregistration (VPC, NAT gateway, Elastic IP, ALB, ECS cluster, log groups, RDS instance, subnet group, parameter group, SQS queues, managed master secret, ACTIVE task definitions, platform SSM parameters):

```
[]
[]
[]
[]
[]
[]
[]
[]
[]
null
[]
[]
[]
```

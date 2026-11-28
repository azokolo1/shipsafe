# M4C: data tier session (2026-11-28)

Stack: `infra/platform` after PR #26 (M4B), image `13af04e` (`sha256:401a2d39ee85f2c8d69d9e74ee12ee8b74ec774d71e31e2c474320720b8c814c`). Applied from `main`, tested, destroyed in the same session; billed as one hour (about $0.17).

## Timings

| Step | Result |
|---|---|
| Apply on an empty stack | 66 resources, 7m09s |
| RDS `db.t4g.micro` creation | 6m19s (the longest step; ALB 2m23s and NAT gateway 1m47s in parallel) |
| Migration task | exit 0, about 20 s: `0001_jobs`, `0002_app_role`, `count: 2` |
| Destroy (saved plan) | 66 destroyed; ECS API service 3m18s (draining), worker 2m00s, **RDS 1m44s** (no backups, no final snapshot), NAT gateway 1m17s. Total not captured. |
| After destroy | state empty; all 11 leftover checks clear, including RDS, its subnet and parameter groups, both queues and the managed master secret (deleted immediately with the instance) |

## Results

| Test | Result |
|---|---|
| Migrations with the master secret injected by ECS | exit 0; the password never appeared in Terraform, state or Git |
| Happy path: `POST /jobs` (echo) to `GET /jobs/{id}` | `done`, 1 attempt, result recorded. The API and worker signed in as `shipsafe_app` with IAM tokens over `verify-full` TLS |
| Worker stopped mid-job (50 s sleep, stopped 10 s in) | no `job done` from the stopped task (killed at the 30 s stop timeout); the replacement received the same message at 05:09:37, **exactly 120 s** (the visibility timeout) after the first receive at 05:07:37; `done` on attempt 2 |
| Poison message (`op: fail`) | live: failure recorded with its error, message not deleted, redelivered (attempts 1 to 2, about 2 minutes apart). The session loop was stopped before the third attempt |
| Redrive to the DLQ | proven separately with the two queues only (`-target`, created and destroyed in minutes): receives 1, 2, 3, then the fourth found nothing; the DLQ held `{"job_id":"redrive-test"}` with receive count 4 |

The poison-message path is therefore evidenced in two parts; an uninterrupted run is planned for the next session.

## Finding: services started before the migration

The first `POST /jobs` failed. The worker log showed `password authentication failed for user "shipsafe_app"` (the role did not exist yet), then `reconnection attempt in pool 'shipsafe' failed after 300.0 sec`, three seconds before the migration task started. The pool had given up and did not recover; `aws ecs update-service --force-new-deployment` for both services fixed it. API logs were not captured, so its exact failure mode is not proven.

Fixed in M4D:

1. The pool is lazy (`min_size=0`): nothing connects at start-up, so there is nothing to fail before migrations have run.
2. The pool gives up after 60 s instead of 300 s, and then the process exits on purpose (`db_pool_failed`), so ECS replaces it instead of leaving a running but broken task.
3. The runbook runs the migration immediately after apply, before any request. M5 will order it in the pipeline.

## ECR scan

The push of `13af04e` produced a plain OCI image manifest, but no scan appeared (`imageScanStatus: null`), although the repository's `scanOnPush` was `true`. A manual `start-image-scan` returned `LimitExceededException: scan quota per image exceeded`, which suggests a scan was triggered. The registry had no scanning rules. M4D adds a registry-level `SCAN_ON_PUSH` rule in `infra/foundation`; whether it changes the outcome is checked on the next push.

**Resolved in M4D:** the image *was* scanned on push. AWS-native basic scanning does not populate `imageScanStatus` in `DescribeImages`; the result is only in `DescribeImageScanFindings`, which shows a completed scan for `13af04e`, pushed before the registry rule existed. See [4d-verification.md](4d-verification.md).

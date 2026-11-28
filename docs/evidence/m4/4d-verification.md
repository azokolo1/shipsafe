# M4D verification session (2026-11-28)

Purpose: verify the M4D fixes from PR #27 (lazy database pool, registry-level scan-on-push) and record an uninterrupted poison-message run, which M4C proved only in two parts.

Image: `a33cccf`, `sha256:4b1be7f2dbe7f07caf40c20f9dbb236065a9c3e1fc924fe18e7808b5a6ee2359`, pushed 05:51:02 UTC as a single OCI image manifest (`--provenance=false --sbom=false`). `/version` and `terraform output image` both confirmed this image was running.

All times UTC. Platform up from 05:53:19 (apply start) to about 06:24:52 (destroy end), about 32 minutes.

## Summary

| Check | Result |
|---|---|
| Apply on an empty stack | 66 added in 7m14s (434 s); RDS 6m22s, ALB 2m22s, NAT gateway 1m28s |
| Migration | exit 0; `0001_jobs`, `0002_app_role` applied at 06:04:27 |
| Lazy pool | services ran for about 4 minutes before the migration; **0 stopped tasks** in either service and **0 `db_pool_failed`** events, checked after the migration and again at the end |
| First `POST /jobs` | **failed with an unhandled 500** (details below) |
| Later `POST /jobs` | 7 of 7 succeeded on both API tasks (`202`, `done`, attempts 1) |
| Poison → DLQ | **proven in one uninterrupted run** (details below) |
| ECR scan on push | **completed** for `a33cccf` and for `13af04e`; the M4C "missing scan" was a wrong check, not a missing scan |
| Destroy | 66 destroyed in 4m39s (279 s); state empty; 11 of 11 leftover checks clean |

## Poison message → DLQ

Job `2b069e47-9d99-46d8-8a26-9ec289fe0033`, payload `{"op": "fail"}`, submitted 06:07:20. Worker log (`/ecs/shipsafe/worker`):

| Attempt | Started | Outcome |
|---|---|---|
| 1 | 06:07:20.98 | `job_failed`: `JobFailed: failure requested by payload (op=fail)` |
| 2 | 06:09:20.35 | `job_failed` |
| 3 | 06:11:20.32 | `job_failed` |

- Redeliveries were 120 s apart: the queue's visibility timeout.
- Polling every ~15 s, the DLQ first showed 1 message at 362 s. The 4th receive exceeded `maxReceiveCount` 3, so SQS moved the message instead of delivering it.
- DLQ message: body `{"job_id": "2b069e47-…-9ec289fe0033"}`, `ApproximateReceiveCount` 4, `DeadLetterQueueSourceArn` `arn:aws:sqs:eu-west-2:699281550756:shipsafe-jobs`.
- The job record showed `status: failed`, `attempts: 3`. The message carried only the job ID; the database held the outcome.

## First-request failure

- 06:05:42, first `POST /jobs` after the migration, served by API task `f2155c8d…`.
- 06:05:47: `psycopg_pool.PoolTimeout: couldn't get a connection after 5.00 sec`, unhandled, so the client got a plain-text 500; then `error connecting in 'shipsafe-api': connection timeout expired` (libpq's `connect_timeout`).
- That was the task's first database connection, and its first IAM sign-in to this instance (the migration signs in with a password).
- The same task's pool recovered without a restart: it served `POST /jobs` successfully at 06:18:34 and 06:18:44. The other task's first connection at 06:07:20 succeeded.
- RDS events show nothing near 06:05: created 05:57:23, the usual post-create restart at 05:57:49.

**Not established:** why that one connection attempt took over 5 s. It happened once, on a new instance.

**What it exposed, fixed in the follow-up PR:**
1. The pool's request timeout (5 s) equalled one connection attempt's timeout (5 s), leaving no time for a retry. The request timeout is now 15 s.
2. A database timeout surfaced as an unhandled 500. The API now answers **503 with `Retry-After`**.

## ECR scan on push

- Straight after the push, `aws ecr wait image-scan-complete` failed with `ScanNotFoundException`, and `describe-images` showed `imageScanStatus: null`.
- 25 minutes later, `describe-image-scan-findings` showed `COMPLETE` with 1 MEDIUM finding for both `a33cccf` and `13af04e`.
- `13af04e` was pushed before the registry rule existed, so **scan-on-push was already working in M4C.** Two mistakes in the check: AWS-native basic scanning does not populate `imageScanStatus` in `DescribeImages`, and the waiter ran about a second after the push, before the asynchronous scan had started.
- The registry rule stays: AWS is deprecating the repository-level setting (`PutImageScanningConfiguration`) in favour of registry-level configuration.

## Leftover checks after destroy

VPC, NAT gateway, Elastic IP, ALB, ECS cluster, log groups, RDS instance, subnet group, parameter group, managed master secret: all `[]`. SQS queues: `null`.

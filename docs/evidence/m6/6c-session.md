# M6C live session (2026-11-29)

Purpose: prove the M6 alarms, alert emails and dashboard against the real platform, and close two checks carried over from M4D/M5C (a pipeline deploy with the rollout-wait fix, and 503 rather than 500 during a database restart). All times UTC. Platform up from 00:49:21 to about 01:56: **two billable hours, about $0.34**.

## Summary

| Check | Result |
|---|---|
| Apply on the latest release (`982adc6`) | ✅ 82 added in 9m44s (584 s); migration exit 0 |
| Alarms come up quietly | ✅ all 10 went INSUFFICIENT_DATA → OK between 00:50:05 and 00:57:37; none in ALARM during the apply |
| Alert emails | ✅ ALARM and recovery emails arrived for the DLQ and database-unavailable alarms; ❌ **10 OK emails at apply time (noise)**, fixed after the session |
| Rollout-wait fix from M5C | ✅ worker `IN_PROGRESS` ×3 then `COMPLETED`; the job continued |
| Zero-downtime deploy | ✅ 4,235 of 4,235 requests returned 200 |
| Smoke test | ❌ timed out after 10 s on a request that succeeded after 14.9 s (defect in the test; fixed) |
| `deploy-verify` | ⏸ not run: skipped because the deploy job failed |
| DLQ alarm | ✅ ALARM 01:30:30, recovered 01:34:30 after the queue was emptied |
| **503, not 500, during a database restart** | ✅ 113 × 202 and **2 × 503**, no 500s; no task restarted |
| `Retry-After` on those 503s | ⏸ not captured live (unit-tested only) |
| Teardown | ✅ 82 resources destroyed in two runs, after recovering an interrupted destroy; 15 of 15 leftover checks clean |

## 1. Up

- `terraform apply` started 00:49:21: 82 resources in 584 s. NAT gateway 1m28s, ALB 2m13s, RDS 6m29s, API service 1m22s, worker service 3m05s.
- Running the recorded release `982adc6`, with no `tfvars` edit. Migration exit 0.
- Alarm history (INSUFFICIENT_DATA → OK): db-pool-failed 00:50:05, db-unavailable 00:50:27, jobs-dlq-not-empty 00:50:30, jobs-oldest-message-age 00:50:41, api-healthy-targets 00:52:29, alb-target-5xx 00:52:43, slo-fast-burn 00:52:48, alb-p95-latency 00:53:32, rds-cpu 00:57:27, rds-free-storage 00:57:37.
- **Finding:** every one of those transitions sent an "OK" email (10 between 00:50 and 00:57), because `ok_actions` fire on the first evaluation too. Alerts that mean nothing teach people to ignore alerts. **Fix:** alarms keep `alarm_actions` only; an EventBridge rule emails only ALARM → OK transitions (ADR-0007 addendum).

## 2. Pipeline deploy: PR #39 → `fbc4f5c`

CI run 46209966860:

| Time | Event |
|---|---|
| 01:14:24 | `deploying fbc4f5c` (`sha256:da4c0489…`) |
| 01:19:00 | `stable after 217s` |
| 01:19:01 | `shipsafe-api:10 COMPLETED` |
| 01:19:02–01:19:24 | `shipsafe-worker:6 IN_PROGRESS` ×3 |
| 01:19:35 | `shipsafe-worker:6 COMPLETED`: **the M5C fix works** |
| 01:19:39 | `/version = fbc4f5c on 10 of 10 requests` |
| 01:19:49 | smoke `POST /jobs`: curl exit 28 (timeout after 10 s); job failed; `deploy-verify` skipped |

API log for that request (new task `fbc4f5c`):

| Time | Event |
|---|---|
| 01:19:44.557 | `error connecting in 'shipsafe-api': connection timeout expired` |
| 01:19:50.589 | `error connecting in 'shipsafe-api': connection timeout expired` |
| 01:19:54.410 | `job queued`; `POST /jobs` 202, `duration_ms: 14857.3` |

- **The M4D pool fix held:** with the old 5 s pool wait this would have been a 500; the pool retried and the request succeeded.
- **Defect in the smoke test:** it allowed 10 s, less than the API's own 15 s database wait. Fixed: 40 s and one retry.
- **The slow first connection is repeatable** (once in M4D, twice in a row here) and came within 0.15 s of the pool's limit: a client on a brand-new task could get a 503. Cause not established. Changes: connect timeout 10 s, pool wait 25 s, and each connection attempt and IAM token logged with its duration, to measure it next session.

### Traffic during the deploy

`GET /version` every 0.5 s: **4,235 requests, 4,235 × HTTP 200.** 1,661 consecutive responses from `982adc6`, then old and new versions interleaved while both were registered, then `fbc4f5c`.

## 3. Poison message → DLQ alarm → recovery

| Time | Event |
|---|---|
| 01:21:14 | `POST /jobs` with `{"op":"fail"}` (job `9a3e7886…`) |
| 01:28:25 | first poll: DLQ already holds 1 message |
| 01:30:30 | `shipsafe-jobs-dlq-not-empty` → ALARM ("1 datapoint [1.0 (01:28:00)] was greater than the threshold (0.0)"); email received |
| 01:31:10 | DLQ purged (the deliberate fix) |
| 01:34:30 | → OK ("1 datapoint [0.0 (01:32:00)]"); email received |

Detection lag: about 2.5 minutes from the first datapoint showing the message (01:28) to the ALARM email; about 3.3 minutes from the purge to the OK email.

## 4. Dashboard

Screenshots of the `shipsafe` dashboard at about 01:25 and 01:36: alarm list; requests and 5xx; p50/p95 latency; healthy targets (a brief 3 during the rollout); queue and DLQ; ECS CPU/memory (the rollout dip); RDS CPU and connections, and the `DbUnavailable` count during the restart.

## 5. Database restart: 503, not 500

- RDS events: `DB instance shutdown` 01:35:37, `DB instance restarted` 01:35:52.
- `POST /jobs` every ~2 s for 4 minutes: **113 × 202, 2 × 503, no other status codes.**
- `shipsafe-db-unavailable`: datapoint 2.0 at 01:35 → ALARM 01:36:27 (email) → OK 01:42:27 (email).
- `shipsafe-db-pool-failed` stayed OK; 0 stopped tasks in either service: the outage was short enough that no pool gave up.
- **Not shown live:** the `Retry-After` header. The header check ran after the database had recovered and got a 202.

## 6. Down: an interrupted destroy, recovered

- A destroy started at 01:43:32 in another terminal, which was closed mid-run. It left the S3 state lock held, an orphaned `terraform-provider-aws` process (PID 57246, parent `/init`) and 36 resources in state (last written 01:44:06).
- A second destroy at 01:44:57 was refused by the lock, which is correct behaviour.
- Checks before unlocking: no `terraform` process; the `.tflock` object present; state unchanged over 30 s. The orphaned process was killed and the lock force-released with its ID.
- New destroy plan: `0 to add, 0 to change, 25 to destroy` (refresh dropped 11 resources the first run had already deleted). Started 01:52:14, completed in 241 s (RDS 3m55s). State: 0.
- Pipeline-registered revisions deregistered. **15 of 15 leftover checks clean** (14 `[]`, SQS `null`).
- Runbook updated: keep the destroy terminal open; how to recover an interrupted destroy safely.

## Fixed after the session (PR following this evidence)

| Problem | Change |
|---|---|
| 10 OK emails per apply | `ok_actions` removed; EventBridge rule emails ALARM → OK only |
| Smoke test shorter than the API's database wait | 40 s, one retry |
| Slow first connection | connect timeout 10 s, pool wait 25 s; `db_connect` and `db_iam_token` duration logs |
| Interrupted destroy | runbook: keep the terminal open; recovery procedure |

Still to prove in a follow-up session: `deploy-verify`, the measured first-connection time, and `Retry-After` live.

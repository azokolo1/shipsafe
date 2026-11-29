# M6 follow-up session (2026-11-29)

Purpose: prove what M6C left open: `deploy-verify`, recovery-only OK emails, a measured first database connection, and `Retry-After` on a live 503. All times UTC. Platform up from 02:23:26 (apply start) to about 03:06:53 (destroy end), about 43 minutes: one billable hour, about $0.17.

## Summary

| Check | Result |
|---|---|
| Apply on the latest release (`b60ce58`, with connection timing) | ✅ 82 added in 7m15s (435 s); migration exit 0 |
| Pipeline deploy, end to end | ✅ `eadf127`: migration, rollout, worker IN_PROGRESS ×3 then COMPLETED, `/version` 10/10, smoke job done: **the first fully green deploy job** |
| **`deploy-verify`** | ✅ waited 240 s; all 10 alarms `OK`; `no ShipSafe alarm in ALARM` |
| **503 with `Retry-After`, live** | ✅ 109 × 202, **2 × 503 with `retry-after=5`**, no 500s |
| **No emails during the apply** | ✅ 0 emails between apply start (02:23) and the deliberate ALARM at 02:53; M6C sent 10 |
| **Recovery email from the EventBridge rule** | ✅ ALARM email 02:53:33, "RECOVERED" email 02:59:33 |
| First database connection | ✅ measured: 1 of 6 took 5.8 s; IAM token under 1 ms every time |
| Traffic during the deploy | ⚠️ 1,669 of 1,670 requests returned 200; one got no response (below) |
| Teardown | ✅ 82 destroyed in 4m48s; 3 pipeline revisions deregistered; 15 of 15 leftover checks clean |

## 1. Up

`terraform apply` started 02:23:26: 82 resources in 435 s (NAT gateway 1m37s, ALB 2m21s, RDS 6m18s). Running `b60ce58`, the release that adds `db_connect` and `db_iam_token` timing. Migration exit 0.

## 2. First database connections, measured

Four `POST /jobs` straight after the migration: 6.19 s, 0.63 s, 0.08 s, 0.06 s (all 202).

| Task | When | IAM token | Connect |
|---|---|---|---|
| API `344c4344` | first request after apply | 0.9 ms | **5,772 ms** (ok) |
| API `380db69b` | first request | 0.9 ms | 473 ms |
| worker `6a57af71` | first job | 0.9 ms | 548 ms |
| API `945d9069` | after the deploy | 0.6 ms | 261 ms |
| API `a80165a3` | after the deploy | 0.9 ms | 301 ms |
| worker `4a376890` | after the deploy | 0.5 ms | 245 ms |

- **Token generation is not the cause:** under 1 ms every time, including the first call (which also fetches the task role's credentials).
- **The slow part is the connection itself:** TCP, TLS or the database's check of the IAM token. It is **intermittent**: 1 of 6 first connections here, 2 consecutive in M6C, 1 in M4D.
- The 5.8 s attempt **would have timed out under the old 5 s connect limit**; with 10 s it succeeded and the client got a 202 after 6.2 s.
- **Root cause not established.** Mitigation in place (10 s connect limit, 25 s pool wait) and the timing logs will show any regression. Next diagnostic step, for M10: correlate with RDS logs or Performance Insights during a slow attempt.

## 3. Pipeline deploy: PR #41 → `eadf127`

CI run 46216589674, every job green:

| Time | Event |
|---|---|
| 02:39:51 | `deploying eadf127` (`sha256:15b6696e…`) |
| 02:44:28 | `stable after 217s` |
| 02:44:29 | `shipsafe-api:12 COMPLETED` |
| 02:44:30–02:44:52 | `shipsafe-worker:8 IN_PROGRESS` ×3 |
| 02:45:03 | `shipsafe-worker:8 COMPLETED` |
| 02:45:07 | `/version = eadf127 on 10 of 10 requests` |
| 02:45:08 | `smoke job 5acc39b2…: done` |
| 02:45:20 → 02:49:22 | `deploy-verify`: 240 s settle; 10 alarms listed, all `OK`; `no ShipSafe alarm in ALARM` |

### Traffic

`GET /version` every 0.5 s from 02:34:38 to 02:50:38: **1,670 requests; 1,669 returned 200.** One request at 02:37:54.272 returned no response within the 3 s client timeout (`000`). That was during the release build, about two minutes **before** the rollout began (02:39:51); no 5xx was recorded. Cause unknown; recorded as observed.

## 4. Database restart: 503 with Retry-After, and the alert pair

- Reboot requested 02:52:38.
- `POST /jobs` every ~2 s for 4 minutes: **109 × 202, 2 × 503**, both `retry-after=5` (02:52:48, 02:52:59). No 500s.
- `shipsafe-db-unavailable`: datapoint 2.0 at 02:52 → **ALARM 02:53:33** (email: "ALARM: shipsafe-db-unavailable"; its "State Change Actions" now list no OK action) → OK 02:59:33.
- **"RECOVERED: CloudWatch alarm shipsafe-db-unavailable went from ALARM back to OK at 2026-11-29T02:59:33Z (UTC)."**: the EventBridge rule's email, at 02:59.

## 5. Down

- Destroy started 03:02:05 in one terminal, kept open: 82 destroyed in 288 s (NAT gateway 1m10s, worker service 1m47s, API service 2m47s, RDS 1m51s). State: 0.
- Pipeline revisions deregistered: `shipsafe-api:12`, `shipsafe-worker:8`, `shipsafe-migrate:8`.

Leftover checks:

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
[]
[]
```

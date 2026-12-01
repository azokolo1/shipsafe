# M7D live session: canary deploys and alarm-based rollback (2026-12-01)

Purpose: prove ADR-0008 against AWS: a faulty canary rolled back by its alarms, a good canary deployed through the pipeline under traffic, and `deploy.sh` refusing to inherit a test revision. All times UTC. Platform up from 00:05:58 (apply start) to 01:17:45 (destroy end), about 72 minutes: two started hours, about $0.34 (estimated from the hourly rates, not from the bill).

## Summary

| Check | Result |
|---|---|
| Apply with the canary configuration (first time in AWS) | ✅ 90 added in 443 s; migration exit 0; 14 alarms |
| **Faulty canary rolled back by an alarm** | ✅ `ROLLBACK_SUCCESSFUL`, "rolled back because of one or more active alarms", triggered by the canary target group's 5xx alarm; rollback started 13 s after the alarm |
| Exposure during the faulty canary | 24 of 399 `POST /jobs` failed in a 3m44s window (about 6%); 0 of 823 `GET` failed |
| **Good canary through the pipeline** | ✅ `984ac08`: 10% at 00:53:36, 100% at about 00:58:50, `COMPLETED` after 782 s; smoke test 10/10; `deploy-verify` 14 of 14 alarms OK |
| Traffic during the good canary | ✅ 2,352 of 2,352 `GET` returned 200; 2,270 of 2,270 `POST` returned 202 |
| **No inheritance of the test revision** | ✅ `registered …/shipsafe-api:15 (from shipsafe-api:13)`; `:15` has no `FAULT_*` variable |
| Teardown | ✅ 90 destroyed in 276 s; 4 deploy revisions deregistered; 16 of 16 leftover checks clean |

## 1. Up

- `terraform apply` started 00:05:58: **90 resources in 443 s** (NAT gateway 1m46s, ALB 2m11s, RDS 6m21s), the first apply with `strategy = "CANARY"`, the second target group, the production listener rule and the ECS infrastructure role. No errors.
- Image: release `e8fea58` (`sha256:f5cb8fe6…0259`), from SSM. Migration exit 0.
- `/version` → `e8fea58`; an echo job reached `done` in 1 attempt; 14 alarms.
- `shipsafe-api-healthy-targets` went into ALARM during start-up, before the tasks were healthy, and recovered at 00:16:35 (the "RECOVERED" email from the EventBridge rule). Expected behaviour (runbook, M6).
- **Production was already on `shipsafe-api-alt`.** Observed later in the session: target health `shipsafe-api` empty, `shipsafe-api-alt` 2 healthy; listener-rule weights `shipsafe-api 0 / shipsafe-api-alt 100` with the service still on the revision Terraform created. This indicates ECS treated the service's creation as a deployment into the alternate group (not confirmed from AWS documentation).

## 2. Faulty canary: a hand-registered revision with `FAULT_JOBS_5XX_RATE=0.5`

`shipsafe-api:14` was registered from the running `shipsafe-api:13` with one added variable, `FAULT_JOBS_5XX_RATE=0.5` (half of `POST /jobs` requests return 500), and deployed with `update-service` as admin, outside the pipeline, on purpose.

| Time | Event | Source |
|---|---|---|
| 00:33:21 | `update-service` to `:14` | terminal |
| 00:33:24 | service deployment `Z97Z…` starts; at 00:34:19: `IN_PROGRESS`, stage `SCALE_UP`, monitoring the 4 rollback alarms | ECS |
| **00:35:25.8** | first 500 | `POST` log |
| 00:38:19 | `shipsafe-alb-target-5xx` ALARM: 6 in the 00:35 minute | email |
| **00:38:50** | `shipsafe-api-primary-5xx` (target group `shipsafe-api`) ALARM: 6 in the 00:35 minute, threshold 3 | email |
| **00:39:03.5** | **rollback starts**: "Service deployment rolled back because of one or more active alarms" | ECS |
| 00:39:09.9 | last 500 | `POST` log |
| 00:39:53.8 | deployment finished: `ROLLBACK_SUCCESSFUL`; service back on `:13` | ECS |
| 00:39:19 – 00:42:50 | RECOVERED emails: `alb-target-5xx` (twice; it fired again on the 00:38 minute, 6 errors) and `api-primary-5xx` | email |

ECS's record of the deployment:

```
status:              ROLLBACK_SUCCESSFUL
reason:              Service deployment rolled back because of one or more active alarms.
alarms.status:       TRIGGERED
triggeredAlarmNames: [shipsafe-api-primary-5xx]
started:             2026-12-01T00:33:24.260Z
rollback.startedAt:  2026-12-01T00:39:03.458Z
finished:            2026-12-01T00:39:53.844Z
```

Traffic (one request every ~0.6 s per loop):

| Loop | Requests | Result |
|---|---|---|
| `GET /version` (unaffected by the fault) | 823 | 823 × 200 |
| `POST /jobs` | 773 | 749 × 202, **24 × 500**, all between 00:35:25.8 and 00:39:09.9 |

- In the exposure window, 24 of 399 `POST` requests failed (6.0%): about what a 10% canary failing half its requests should give.
- **Where the time went:** 3m24s from the first 500 to the alarm (the ALB publishes per-minute metrics, the alarm evaluates them after they arrive), then **13 s** to the start of the rollback, then about 6 s until the last 500. Detection, not ECS, dominates the exposure.
- **The canary was in `shipsafe-api`**, because production was on `shipsafe-api-alt` (section 1). So the alarm that fired was the one named "primary". Alarming on both target groups is what caught it; the role-based names were misleading and M7E renames them after the target groups.
- The weights were not captured during this test: the watch script's rule lookup matched nothing (finding 1). The target group is established from the alarm's dimension (`targetgroup/shipsafe-api/…`) and the target health afterwards.

## 3. Good canary through the pipeline (also the inheritance check)

PR #47 (this file's stub) merged during the fault test → `984ac08`, CI run 46546782068 (#87), every job green:

- **Release:** `sha256:183ca80a80ad255ee674f340b70aaa8618c3566d3ba336a3c11927be0c116b97d33`, provenance and SBOM attestations (`74367570`, `74367584`), recorded in SSM.
- **Approval gate:** GitHub emailed "platform is waiting for your review" at 00:41; the deploy job waited until approved (migration registered 00:51:16).
- **Inheritance guard.** At this point the family's latest revision was the faulty `:14`. The deploy job logged:

```
registered …/shipsafe-migrate:10
registered …/shipsafe-api:15 (from shipsafe-api:13)
registered …/shipsafe-worker:10 (from shipsafe-worker:9)
```

  and `shipsafe-api:15` has no `FAULT_*` variable (`[]`).

| Time | Event | Source |
|---|---|---|
| 00:52:09 | `PRIMARY shipsafe-api:15 IN_PROGRESS 0`, `ACTIVE :13 COMPLETED 2`; weights `shipsafe-api 0 / -alt 100` | watch |
| 00:53:04 | 2 new tasks running | watch |
| **00:53:36** | weights **`shipsafe-api 100 / shipsafe-api-alt 900`**: 10% to the new version (ECS writes relative weights) | watch |
| 00:53:36.5 | first response from `984ac08` | `GET` log |
| ~00:58:50 | full shift; last response from `e8fea58` at 00:58:50.3 | `GET` log |
| 01:05:10 | `shipsafe-api:15 COMPLETED` after **782 s**; worker `:10` COMPLETED; smoke `/version = 984ac08` 10/10, echo job done | deploy job |
| +4m15s | `deploy-verify`: 14 of 14 alarms `OK` | CI |
| 01:09:58 | weights `shipsafe-api 100 / shipsafe-api-alt 0`; single `PRIMARY :15 COMPLETED 2`; `ALARM: none` | watch |

Traffic, from before approval until after `deploy-verify`:

| Loop | Requests | Result |
|---|---|---|
| `GET /version` | 2,352 | **2,352 × 200** (1,364 from `984ac08`, 988 from `e8fea58`) |
| `POST /jobs` | 2,270 | **2,270 × 202** |

## 4. Down

- Destroy started 01:13:07 in one terminal, kept open: **90 destroyed in 276 s** (NAT gateway 1m14s, worker service 1m48s, API service 2m34s, RDS 1m52s). State: 0. Ended 01:17:45.
- Revisions deregistered: `shipsafe-api:14` (the faulty one), `shipsafe-api:15`, `shipsafe-worker:10`, `shipsafe-migrate:10`. (`:13` was Terraform's and went with the destroy.)
- Leftover checks, 16 of 16 clean:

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
[]
```

## Findings

1. **The watch script's rule lookup matched nothing** (`A rule ARN must be specified`): `Priority` is a string in the ELB API and the query compared it with a number. The traffic split during the fault test was therefore not recorded. Fixed in the runbook (`` `"100"` ``).
2. **ECS moved production to `api-alt` when it created the service**, so role-based alarm names ("primary", "alternate") pointed the wrong way. Renamed after the target groups: `shipsafe-tg-api-5xx`, `shipsafe-tg-api-alt-5xx`, `-p95`.
3. **Measured exposure window: 3m44s,** almost all detection. Faster detection would need a pre-traffic test (M7C, deferred) or a shorter metric path; ECS itself reacted in 13 s.
4. **Revision numbers carry on across sessions** (`:13`, not `:1`). The session script assumed otherwise; the runbook now says so.
5. **Sequencing slip:** without the watch output, the "alarms clear" wait passed before the fault had produced any errors, and the evidence PR was merged while the faulty canary was still running. No harm (the deploy waited for approval, by which time the rollback had finished), but the runbook now says to wait for every alarm to be OK before deploying again: ECS checks them throughout a deploy.
6. **A canary deploy takes 782 s,** inside `deploy.sh`'s 1,500 s deadline for the API; a session with one canary deploy needs two started hours.

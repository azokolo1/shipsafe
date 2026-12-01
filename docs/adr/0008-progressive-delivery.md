# ADR-0008: Progressive delivery with ECS canary deployments

- **Status:** Accepted
- **Date:** 2026-11-29

## Context

Since M3 the API service has used ECS rolling deployments: new tasks replace old ones as they pass health checks, and the deployment circuit breaker rolls back if they never become healthy (proven in M5C). That catches a version that **can't start**. It doesn't catch a version that starts, passes `/readyz`, and then **returns errors or slows down** for real requests: every user gets the new version as soon as the rollout completes.

ECS now supports linear and canary deployment strategies natively for services behind an Application Load Balancer, using weighted target groups for traffic shifting and CloudWatch alarms for automatic rollback, with Terraform support. M6 gave the platform alarms and an alert route.

This is a portfolio environment, not a commercial production workload. The platform is created and destroyed each session (ADR-0004).

## Decision 1: canary for the API; rolling for the worker

- **API:** ECS deployment controller with the **canary** strategy: **10%** of traffic to the new version for **5 minutes**, then 100%, then a **5-minute bake** before the old version's tasks stop. During the canary both versions run at full size (as rolling deploys already allow, at up to 200%).
- **Worker:** stays a rolling deployment. It has no load balancer, so there's no traffic to shift; the circuit breaker still applies.

| Option | Why not chosen |
|---|---|
| Linear (for example 25% steps) | Smoother, but four bake periods make a time-boxed session long |
| Blue/green (test, then 100% at once) | No gradual exposure: a fault reaches every user at the switch |
| CodeDeploy or a home-made weighted-target-group script | Native ECS strategies now do this with the deployment controller we already use |

## Decision 2: rollback on alarms for the new version's own traffic

- New CloudWatch alarms **per target group**: 5xx responses and p95 latency. They are the deployment's rollback alarms; if any goes to ALARM during the canary or the bake, ECS shifts traffic back and stops the new tasks.
- Load-balancer-wide alarms (M6) aren't enough: with 10% of traffic on the canary, its errors are diluted tenfold in the totals.
- The circuit breaker stays enabled for tasks that never start.

## Decision 3: a pre-traffic test (separate PR, can be dropped)

A test listener on a private port and a small Lambda function run as a deployment lifecycle hook: before any user traffic moves, it calls `/version` and `POST /jobs` on the new version and fails the deployment if either fails. Cost: pennies of Lambda per deploy.

## Decision 4: fault injection to prove the rollback, off by default

Proving alarm-based rollback needs a version that is **healthy but wrong**, which a crashing container (M5C) can't simulate.

- `FAULT_JOBS_5XX_RATE` (0 to 1, default 0): the share of `POST /jobs` requests answered with HTTP 500. Health checks and `/version` are unaffected, so the task stays healthy. The check happens before anything is written: a faulted request leaves no job record and no message.
- Out-of-range values stop the app at start-up. A non-zero rate logs a warning (`fault_injection_enabled`) at start-up, and every faulted request logs `fault_injected`.
- **Never set in Terraform or the pipeline.** It is switched on only in a task-definition revision registered by hand, with admin credentials, during a live test. Nothing broken is merged to `main`.

**Rejected:** merging a deliberately broken commit. More realistic, but it puts a broken release in `main` and in the release record.

### Guarding against inheriting a test revision

`deploy.sh` builds each new revision from an existing one. In M5C it used the family's **latest** revision. After a fault-injection test, the latest revision is the faulty one, so the next deploy would have **copied the fault into a real release**. M7B therefore changes `deploy.sh` to:

1. base the new API revision on the revision the **service is currently running** (after a rollback, the good one), not the family's latest; and
2. remove any `FAULT_*` environment variables from the new revision, as a second barrier.

## Consequences

- A faulty release reaches about 10% of requests for at most the time it takes its alarm to fire, instead of 100% at once.
- Deploys take longer: the canary bake plus the final bake add about 10 minutes. The pipeline's timeouts grow accordingly.
- Session cost is unchanged per hour, but sessions with two test deploys may run into a second hour (about $0.17–0.34).
- Free resources added: a second target group, listener rules, per-target-group alarms (alarm metrics beyond the free tier cost fractions of a penny per session).

## Delivery

| PR | Scope |
|---|---|
| M7A | this ADR; `FAULT_JOBS_5XX_RATE` with tests |
| M7B | canary strategy, second target group and listener rules, per-target-group rollback alarms; `deploy.sh` (running revision as base, strip `FAULT_*`, bake-aware waits) and `deploy-verify` |
| M7C | pre-traffic test: test listener and Lambda hook |
| M7D | live session: a good canary under traffic; a faulty canary rolled back by its alarms |
| M7E | close-out |

## Addendum (M7B implementation)

- **Routing:** the HTTPS listener's default action is now a 404; all production traffic goes through a listener rule (`/*`, priority 100) that forwards to both target groups with weights. ECS changes the weights; Terraform ignores changes to the rule's action.
- **ECS infrastructure role** (`shipsafe-ecs-infrastructure-lb`): trust policy as documented by AWS (`ecs.amazonaws.com`), permissions from the AWS-managed `AmazonECSInfrastructureRolePolicyForLoadBalancers`. The deploy role may pass it to ECS only.
- **Terraform ignores `load_balancer` on the API service** as well as `task_definition`: each canary deploy swaps which target group serves production.
- **Healthy-targets alarm** now sums both target groups. After a canary deploy the old group is empty, and the M6 alarm (one group only) would have fired after every deploy.
- **Rollback alarms:** 5xx (3 or more in a minute) and p95 latency (over 1 s for 2 minutes) for each target group: 4 alarms, also emailed.
- **`deploy.sh`:** new revisions come from the service's running revision with `FAULT_*` variables removed; no `services-stable` waiter (a canary outlasts its 10-minute limit); polls for ECS's verdict with deadlines of 25 minutes (API) and 10 minutes (worker).
- Platform resources: 82 → 90. Leftover checks: 15 → 16 (target groups).

## Results (M7D, 2026-12-01) and changes (M7E)

Evidence: [M7D session](../evidence/m7/7d-session.md).

- **Alarm-based rollback works.** A hand-registered revision with `FAULT_JOBS_5XX_RATE=0.5` reached about 10% of traffic; ECS recorded `ROLLBACK_SUCCESSFUL` ("rolled back because of one or more active alarms"), triggered by the 5xx alarm of the canary's target group. 24 of 399 `POST /jobs` requests in the 3m44s exposure window failed; no `GET` failed.
- **Detection, not reaction, dominates the exposure window.** About 3.5 minutes from the first 5xx to the alarm (ALB metric delivery and evaluation); 13 s from the alarm to the rollback.
- **A good canary deploys with no errors:** 2,352 of 2,352 `GET` and 2,270 of 2,270 `POST` requests succeeded during a pipeline deploy (782 s, 10% for about 5 minutes, then 100%, then the bake).
- **The inheritance guard works:** with the faulty revision as the family's latest, `deploy.sh` built `shipsafe-api:15 (from shipsafe-api:13)`, the running revision, with no `FAULT_*` variable.
- **ECS moves production at service creation.** At the start of the session production was already on `api-alt`, so the canary went to `api`. Alarming on both target groups is what caught it. The alarms were named by role (`primary`, `alternate`), which proved misleading; M7E renames them after their target groups (`shipsafe-tg-api-*`, `shipsafe-tg-api-alt-*`).
- **M7C (pre-traffic test hook) deferred:** the alarm path is proven; a test listener and Lambda hook would catch failures before any user traffic, at the cost of more moving parts. Revisit after M8.

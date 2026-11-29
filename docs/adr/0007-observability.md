# ADR-0007: Observability for an ephemeral platform

- **Status:** Accepted
- **Date:** 2026-11-28

## Context

Up to M5, every check was manual: a `curl` loop counting HTTP 200s, `aws logs filter-log-events` for `db_pool_failed`, reading the dead-letter queue depth, watching ECS events. Nobody is told when something breaks.

Constraints:

- `infra/platform` exists only during working sessions (ADR-0004), typically under an hour.
- The monthly budget alert is $40; the account currently costs about $2/month.
- The CloudWatch always-free tier covers 10 custom metrics, 10 standard-resolution alarm metrics, 3 dashboards of up to 50 metrics each, and 5 GB of log ingestion and storage. Dashboards and alarms beyond it are billed by the hour while they exist.

This is a portfolio environment, not a commercial production workload.

## Decision 1: alarms and dashboard are ephemeral; the alert route is persistent

| Lives in | What | Why |
|---|---|---|
| `infra/bootstrap` (persistent) | SNS topic `shipsafe-alerts` with an email subscription; Cost Anomaly Detection monitor and subscription | Alerts need a destination that outlives sessions; cost anomalies happen whether or not the platform is up |
| `infra/platform` (ephemeral, M6B) | log metric filters, 10 alarms, 1 dashboard | They describe resources that only exist during a session. Persistent alarms on missing resources would sit in `INSUFFICIENT_DATA` and teach us to ignore them |

The alert email address is the one already used by the budget (`budget_email`, sensitive, in git-ignored `terraform.tfvars`).

## Decision 2: email through SNS

Free at this volume and nothing else to run. Chat integration (Slack) needs a workspace connected to AWS: more setup with no gain for a single maintainer.

The topic is **not KMS-encrypted**. CloudWatch alarms can't publish to a topic encrypted with the AWS-managed SNS key, so encryption would need a customer-managed key (about $1/month, already the largest line on this account's bill) to protect alarm names and states, which aren't secret. The Checkov finding is skipped with this reason. The topic policy allows publishing only by this account's CloudWatch alarms (`aws:SourceAccount`) and by Cost Anomaly Detection.

## Decision 3: SLO from ALB metrics, with a burn-rate alarm

- **SLI:** availability = requests that did not end in a 5xx (from the targets or the load balancer) ÷ all requests, from ALB metrics via metric math.
- **SLO:** 99.5%, so an error budget of 0.5%.
- **Alarm:** fast burn, error budget consumed more than 14.4× faster than sustainable over both 5 minutes and 1 hour.

CloudWatch Application Signals SLOs were rejected for now: they need an OpenTelemetry collector alongside every task (more Fargate cost) and are billed separately. They suit a long-running service.

**Limit, stated plainly:** with the platform up for about an hour at a time, this demonstrates the mechanism (the alarm fires when errors burn the budget). It doesn't measure a month of reliability.

## Decision 4: the 10 free alarms

| # | Alarm | Source |
|---|---|---|
| 1 | ALB 5xx rate | ALB metrics |
| 2 | ALB p95 target response time over 1 s | ALB metrics |
| 3 | healthy API targets below 2 | ALB metrics |
| 4 | dead-letter queue not empty | SQS metrics |
| 5 | oldest job message older than 5 minutes | SQS metrics |
| 6 | `db_pool_failed` events | log metric filter |
| 7 | `db_unavailable` (HTTP 503) events | log metric filter |
| 8 | RDS CPU above 80% | RDS metrics |
| 9 | RDS free storage low | RDS metrics |
| 10 | SLO fast burn | metric math |

The deploy job will also fail if any ShipSafe alarm is in `ALARM` after a rollout (M6B).

## Decision 5: tracing deferred to M10

FastAPI ships OpenTelemetry hooks, but ShipSafe configures no trace exporter. Metrics and logs answer today's questions; a collector sidecar and X-Ray are a later trade-off.

## Cost Anomaly Detection

- An AWS-services monitor (one allowed per account) and an `IMMEDIATE` subscription to the SNS topic for anomalies with a total impact of **$2 or more**: small enough to matter on a ~$2/month account, large enough to ignore noise.
- If the account already has an AWS-services monitor (for example one created in the console), it is imported into Terraform rather than duplicated.

## Consequences

- Expected extra cost: effectively $0. Everything ephemeral exists for about an hour per session; everything persistent is free.
- One manual step: confirming the SNS email subscription.
- Alarm thresholds are first guesses. M6C deliberately triggers alarms to check they fire, and that they don't fire on a healthy platform.

## Addendum (M6B implementation)

- **SLO alarm: one 5-minute window, not 5 minutes and 1 hour.** The platform is up for about an hour, so a 1-hour long window would rarely complete. The alarm fires when 7.2% or more of requests fail over 5 minutes (0.5% budget × 14.4), and ignores windows with fewer than 20 requests. This catches a fast burn; it can't tell a short spike from a sustained one the way a two-window alarm would.
- **Alarm metrics: 12, not 10.** CloudWatch counts each metric in a metric-math alarm, and the SLO alarm uses three. The two beyond the free tier cost $0.10 per alarm metric-month, billed by the hour: fractions of a penny per session.
- **Custom metrics: 2** (`ShipSafe/DbPoolFailed`, `ShipSafe/DbUnavailable`), from log metric filters on the JSON events the app already writes. Inside the free tier.
- **Post-deploy alarm check** (`deploy-verify`) uses the read-only plan role, after a 4-minute settle period, and also fails if fewer than 10 ShipSafe alarms exist: an empty list must not count as "quiet".
- Platform resources: 68 → 82 (3 metric filters, 10 alarms, 1 dashboard). Leftover checks: 13 → 15.

## Addendum (after M6C, 2026-11-29)

- **Recovery emails only for real recoveries.** `ok_actions` on an alarm also fire on its first evaluation (INSUFFICIENT_DATA → OK): M6C's apply sent 10 such emails. The alarms now have `alarm_actions` only, and an EventBridge rule in `infra/bootstrap` (`shipsafe-alarm-recovered`) emails ALARM → OK transitions for any `shipsafe-*` alarm. The topic policy lets only that rule publish on EventBridge's behalf (`aws:SourceArn`).
- **The slow first database connection is repeatable.** M4D: one 5 s connect timeout on a new task. M6C: two in a row, then success; the request returned 202 after 14.9 s, 0.15 s inside the pool's 15 s limit. Cause not established. The connect timeout is now 10 s and the pool wait 25 s, and every connection attempt and IAM token is logged with its duration (`db_connect`, `db_iam_token`), so the next session measures the real time instead of seeing timeouts.
- **The deploy smoke test** allowed 10 s for `POST /jobs`, less than the API's own database wait, and failed a request that succeeded. It now allows 40 s and retries once.

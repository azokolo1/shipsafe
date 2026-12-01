# Runbook: platform session (up, migrate, verify, down)

`infra/platform` is destroyed at the end of every working session (ADR-0004, ADR-0005). Use this runbook every time.

**Cost:** about $0.17/hour while up: NAT gateway, ALB, RDS `db.t4g.micro`, 3 Fargate tasks (2 API, 1 worker), 3 public IPv4 addresses. The ALB, NAT gateway and RDS bill per **started** hour, so batch work into one session.

**Measured timings (M4C and M4D, 2026-11-28):** apply 7m09s / 7m14s on an empty stack, of which RDS creation 6m19s / 6m22s; migration task about 20 s; destroy 4m39s in M4D (RDS 1m53s, ECS API service 2m38s, connection draining).

**Measured in M7D (2026-12-01, 90 resources):** apply 443 s (RDS 6m21s); a canary pipeline deploy 782 s from `update-service` to `COMPLETED`, then `deploy-verify` 4m15s; destroy 276 s (API service 2m34s). A session with one canary deploy runs past an hour: plan for two started hours (about $0.34).

**Time box:** note the time when apply starts. At 50 minutes, start **Down** unless you will finish within 10 minutes.

## Before you start

```bash
cd ~/shipsafe && git switch main && git pull
aws sso login --profile shipsafe-admin
export AWS_PROFILE=shipsafe-admin
aws sts get-caller-identity --query Account --output text      # 699281550756

# The platform starts on the latest release (ADR-0006): the digest the release job recorded
DIGEST=$(aws ssm get-parameter --name /shipsafe/release/image-digest --query Parameter.Value --output text)
aws ecr describe-images --repository-name shipsafe --image-ids imageDigest="$DIGEST" \
  --query 'imageDetails[0].{tags:imageTags,pushed:imagePushedAt}'
```

`terraform.tfvars` no longer has an `image_tag` (M5C). If an old copy still does, delete that line; Terraform only warns about it.

### Scan result for a newly pushed image

Basic scanning runs on push (registry rule in `infra/foundation/ecr.tf`). It is asynchronous, so allow a minute after the push. AWS-native basic scanning leaves `imageScanStatus` **null** in `describe-images`; read the result from `describe-image-scan-findings`:

```bash
TAG=$(git rev-parse --short=7 HEAD)
aws ecr describe-image-scan-findings --repository-name shipsafe --image-id imageTag="$TAG" \
  --query '{status:imageScanStatus.status,counts:imageScanFindings.findingSeverityCounts}'
```

`ScanNotFoundException` straight after a push means the scan has not started yet: wait and retry.

Allow 60-90 minutes, including the destroy. Do not start a session you cannot finish.

## Up

```bash
cd ~/shipsafe/infra/platform
rm -f platform.tfplan && terraform plan -out=platform.tfplan -no-color | grep -E '^Plan:'   # 90 to add on an empty stack
date +%T; START=$(date +%s)
terraform apply platform.tfplan 2>&1 | tee ~/session-apply.log | grep -E 'Creation complete after [0-9]+m|Apply complete|Error'
echo "apply took $(( $(date +%s) - START ))s"
```

## Migrate: immediately after apply, before any request

The API and worker start during the apply, before the schema and the `shipsafe_app` role exist. Their connection pools are lazy (no connection until one is needed), so run the migration task straight away and send no `/jobs` requests until it has exited 0.

```bash
CLUSTER=$(terraform output -raw ecs_cluster_name)
TD=$(terraform output -raw migrate_task_definition)
SG=$(terraform output -raw migrate_security_group_id)
SUBNETS=$(terraform output -json private_subnet_ids | jq -r 'join(",")')
MTASK=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "$TD" --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=DISABLED}" \
  --query 'tasks[0].taskArn' --output text)
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$MTASK"
aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$MTASK" --query 'tasks[0].containers[0].exitCode'   # 0
aws logs tail /ecs/shipsafe/migrate --since 10m --format short
```

## Alarms and the dashboard (M6)

The platform creates 14 alarms (`shipsafe-*`: 10 from M6, 4 canary rollback alarms from M7) and the `shipsafe` dashboard; they are destroyed with it. Alarm and recovery (OK) emails go to the `shipsafe-alerts` topic in `infra/bootstrap`.

```bash
aws cloudwatch describe-alarms --alarm-name-prefix shipsafe- --query 'MetricAlarms[].[AlarmName,StateValue]' --output text
echo "https://eu-west-2.console.aws.amazon.com/cloudwatch/home?region=eu-west-2#dashboards/dashboard/shipsafe"
```

New alarms start in `INSUFFICIENT_DATA` and move to `OK` as metrics arrive. An `ALARM` email during apply (before the tasks are healthy) is a finding to record, not a reason to stop. After every pipeline deploy, `deploy-verify` waits 4 minutes and fails if any alarm is in `ALARM`.

## Canary deploys (M7)

The API deploys as a canary (ADR-0008): the new version gets 10% of traffic for 5 minutes, then 100%, then a 5-minute bake before the old tasks stop. Measured in M7D: 782 s from `update-service` to `COMPLETED`. The worker stays a rolling deploy.

- **Which target group serves production changes with every deploy.** ECS also moved it when it created the service: at the start of the M7D session production was on `shipsafe-api-alt`, with weights `shipsafe-api 0 / shipsafe-api-alt 100`. Never assume `shipsafe-api` is live.
- **Weights are relative.** ECS wrote the 10% canary as `100` and `900`, not `10` and `90`.
- **Rollback alarms** are named after their target group: `shipsafe-tg-api-5xx`, `shipsafe-tg-api-alt-5xx`, `shipsafe-tg-api-p95`, `shipsafe-tg-api-alt-p95`. One in ALARM during the canary or the bake sends traffic back to the old version. Measured in M7D: about 3.5 minutes from the first 5xx to the alarm (ALB metric delivery and evaluation), then 13 s to the start of the rollback.
- **Revision numbers carry on across sessions:** a family's numbering never restarts, so read the current revision from the service rather than assuming `:1`.
- **Wait for every alarm to be OK before deploying again:** ECS checks the rollback alarms throughout a deploy, so an alarm left in ALARM by an earlier test rolls back a good release.

Watch the weights, the deployments and any alarm every 15 s. `Priority` is a **string** in the ELB API: compare it with `` `"100"` ``, not `` `100` `` (M7D: the numeric comparison matched nothing).

```bash
LB=$(aws elbv2 describe-load-balancers --names shipsafe --query 'LoadBalancers[0].LoadBalancerArn' --output text)
L=$(aws elbv2 describe-listeners --load-balancer-arn "$LB" --query 'Listeners[?Port==`443`].ListenerArn' --output text)
RULE=$(aws elbv2 describe-rules --listener-arn "$L" --query 'Rules[?Priority==`"100"`].RuleArn' --output text)
while :; do
  w=$(aws elbv2 describe-rules --rule-arns "$RULE" --query 'Rules[0].Actions[0].ForwardConfig.TargetGroups[].[TargetGroupArn,Weight]' --output text | sed 's#.*targetgroup/##; s#/[0-9a-f]*\t# #' | tr '\n' ' ')
  d=$(aws ecs describe-services --cluster shipsafe --services shipsafe-api --query 'services[0].deployments[].[status,taskDefinition,rolloutState,runningCount]' --output text | sed 's#arn.*task-definition/##' | tr '\n' ';')
  a=$(aws cloudwatch describe-alarms --alarm-name-prefix shipsafe- --state-value ALARM --query 'MetricAlarms[].AlarmName' --output text)
  echo "$(date +%T) | $w| $d | ALARM: ${a:-none}"
  sleep 15
done
```

ECS's own record of a deployment, including any rollback and the alarm that caused it:

```bash
SD=$(aws ecs list-service-deployments --cluster shipsafe --service shipsafe-api --query 'serviceDeployments[0].serviceDeploymentArn' --output text)
aws ecs describe-service-deployments --service-deployment-arns "$SD" \
  --query 'serviceDeployments[0].{status:status,stage:lifecycleStage,reason:statusReason,rollback:rollback,alarms:alarms,started:startedAt,finished:finishedAt}'
```

## Deploying during a session (M5C)

Merge to `main` as usual. After the `release` job, `deploy-gate` sees the platform is up and the `deploy` job waits for your approval: **Actions → the run → Review deployments → platform → Approve and deploy**. It migrates, rolls both services and smoke-tests. Start the traffic log first if you want evidence of zero downtime.

While a deploy waits for approval, later runs on `main` queue behind it. Approve or reject it promptly. Merges while the platform is down are released and recorded, not deployed: the next apply starts on them.

## Verify

```bash
URL=https://shipsafe.regopsintelligence.com
curl -sS "$URL/"; echo
curl -sSI "http://shipsafe.regopsintelligence.com/" | head -1     # 301

ID=$(curl -sS -X POST "$URL/jobs" -H 'content-type: application/json' \
  -d '{"payload":{"op":"echo","message":"session check"}}' | jq -r .job_id)
sleep 5; curl -sS "$URL/jobs/$ID" | jq '{status, attempts}'       # done, 1

# No service task should have been replaced, and no pool should have given up
CLUSTER=$(terraform output -raw ecs_cluster_name)
for s in shipsafe-api shipsafe-worker; do
  printf '%s stopped tasks: %s\n' "$s" "$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$s" \
    --desired-status STOPPED --query 'length(taskArns)' --output text)"
done
for g in $(terraform output -raw log_group_name) /ecs/shipsafe/worker; do
  printf '%s db_pool_failed: %s\n' "$g" "$(aws logs filter-log-events --log-group-name "$g" \
    --filter-pattern db_pool_failed --query 'length(events)' --output text)"
done
```

If `POST /jobs` returns 503 (`database unavailable, retry shortly`), retry after the `Retry-After` interval. A 503 is the API reporting a temporary database problem; it is not a failed deployment.

## Traffic log (for any test that changes running tasks)

Start this **before** the change, in its own terminal, and stop it with Ctrl-C afterwards.

```bash
URL=https://shipsafe.regopsintelligence.com
while :; do
  printf '%s %s\n' "$(date +%T.%3N)" "$(curl -s -m 3 -w ' %{http_code}' "$URL/version")"
  sleep 0.5
done | tee ~/traffic.log
```

Summarise with `wc -l < ~/traffic.log`, `grep -cE ' 200$' ~/traffic.log` and `grep -vE ' 200$' ~/traffic.log` (every failure, with its time).

## Down

**Run the destroy in one terminal and keep it open until `Apply complete!`.** In M6C a terminal closed mid-destroy left the state lock held, an orphaned provider process and a half-destroyed stack (see "Recovering an interrupted destroy" below).

```bash
cd ~/shipsafe/infra/platform
terraform plan -destroy -out=destroy.tfplan -no-color | grep -E '^Plan:'    # 90 to destroy
date +%T; START=$(date +%s)
terraform apply destroy.tfplan 2>&1 | tee ~/session-destroy.log | grep -E 'Destruction complete after [0-9]+m|Apply complete|Error'
echo "destroy took $(( $(date +%s) - START ))s"
terraform state list | wc -l                                                # 0
cd ../..
```

A saved destroy plan reports `Apply complete! ... 90 destroyed`, not `Destroy complete`.

### Deregister the revisions the deploy job registered

Terraform deregisters only the task-definition revisions it created. Revisions registered by the deploy job stay `ACTIVE` until deregistered (they cost nothing, but they are leftovers):

```bash
for f in shipsafe-api shipsafe-worker shipsafe-migrate; do
  for td in $(aws ecs list-task-definitions --family-prefix "$f" --status ACTIVE --query 'taskDefinitionArns[]' --output text); do
    aws ecs deregister-task-definition --task-definition "$td" --query 'taskDefinition.[family,revision,status]' --output text
  done
done
```

### Recovering an interrupted destroy

`Error acquiring the state lock` straight after a destroy was interrupted. **Never force-unlock while another Terraform run might still be working.** Check, in this order:

```bash
ps -eo pid,ppid,etime,args | grep -E '[t]erraform'       # any terraform or provider process?
aws s3 ls s3://shipsafe-tfstate-699281550756-eu-west-2/platform/   # is terraform.tfstate.tflock there?
aws s3api head-object --bucket shipsafe-tfstate-699281550756-eu-west-2 --key platform/terraform.tfstate --query LastModified --output text
sleep 30
aws s3api head-object --bucket shipsafe-tfstate-699281550756-eu-west-2 --key platform/terraform.tfstate --query LastModified --output text
```

- A `terraform` process, or a state that changes during the 30 s: a run is still going. Find its terminal and let it finish.
- Only a provider process whose parent is `/init` (orphaned), and a state that doesn't change: the run is dead. `kill` the provider process, then `terraform force-unlock -force` with the lock ID from the error, then plan and apply the destroy again. The new plan refreshes against AWS first, so resources the interrupted run already deleted drop out of it: it must show `0 to add, 0 to change`.

### Leftover checks: all 16 must print `[]` (SQS may print `null`)

```bash
aws ec2 describe-vpcs --filters Name=tag:Project,Values=shipsafe --query 'Vpcs[].VpcId'
aws ec2 describe-nat-gateways --filter Name=tag:Project,Values=shipsafe --query 'NatGateways[?State!=`deleted`].NatGatewayId'
aws ec2 describe-addresses --filters Name=tag:Project,Values=shipsafe --query 'Addresses[].PublicIp'
aws elbv2 describe-load-balancers --query 'LoadBalancers[?LoadBalancerName==`shipsafe`].LoadBalancerArn'
aws ecs describe-clusters --clusters shipsafe --query 'clusters[?status==`ACTIVE`].clusterName'
aws logs describe-log-groups --log-group-name-prefix /ecs/shipsafe --query 'logGroups[].logGroupName'
aws rds describe-db-instances --query 'DBInstances[?DBInstanceIdentifier==`shipsafe`].DBInstanceStatus'
aws rds describe-db-subnet-groups --query 'DBSubnetGroups[?DBSubnetGroupName==`shipsafe`].DBSubnetGroupName'
aws rds describe-db-parameter-groups --query 'DBParameterGroups[?starts_with(DBParameterGroupName, `shipsafe`)].DBParameterGroupName'
aws sqs list-queues --queue-name-prefix shipsafe --query 'QueueUrls'
aws secretsmanager list-secrets --include-planned-deletion --query 'SecretList[?starts_with(Name, `rds!db`)].Name'
aws ecs list-task-definitions --family-prefix shipsafe --status ACTIVE --query 'taskDefinitionArns'
aws ssm get-parameters-by-path --path /shipsafe/platform --query 'Parameters[].Name'
aws cloudwatch describe-alarms --alarm-name-prefix shipsafe- --query 'MetricAlarms[].AlarmName'
aws cloudwatch list-dashboards --dashboard-name-prefix shipsafe --query 'DashboardEntries[].DashboardName'
aws elbv2 describe-target-groups --query 'TargetGroups[?starts_with(TargetGroupName, `shipsafe`)].TargetGroupName'
```

The session is not over until they do. (In M4C, RDS deleted its managed master secret immediately with the instance.)

## Troubleshooting

| Symptom | What to do |
|---|---|
| Plan fails on `data.aws_ecr_image.app` | The tag in `terraform.tfvars` was never pushed. Push it (build with `--provenance=false --sbom=false`) or use an existing tag. |
| Apply waits on an ECS service for more than 10 minutes | Tasks are failing to start: `aws ecs describe-services --cluster shipsafe --services shipsafe-api shipsafe-worker --query 'services[].events[:3].message'` and the service's log group. Do not cancel Terraform. |
| Migration task exit code is not 0 | Read `/ecs/shipsafe/migrate`. Do not send `/jobs` requests until it succeeds. |
| `POST /jobs` returns 503 and the API logs `db_unavailable` | No database connection within 15 s. Retry once. If it persists, check the migration ran, the instance is `available`, and the API task role has `rds-db:connect`. |
| A log shows `db_pool_failed` | A pool could not reach the database for 60 s and the process exited on purpose; ECS replaces the task. If it repeats, the database or the IAM sign-in is failing: check the migration ran and the task role has `rds-db:connect`. |
| Destroy fails with `DependencyViolation` | Network interfaces are still being released. Run the destroy again; it is safe to repeat. |
| `ExpiredToken` mid-session | `aws sso login --profile shipsafe-admin`, then rerun the same command. |
| `Error acquiring the state lock` | Another run holds the S3 lock, or a run was interrupted. Confirm nothing else is running before `terraform force-unlock <ID>`. |
| A leftover check prints a resource | Rerun the destroy. If it is not in state, investigate before deleting anything by hand. |

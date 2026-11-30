#!/usr/bin/env bash
# Deploy a verified release to the running platform (ADR-0006). Run by the deploy job with
# the shipsafe-gha-deploy role, after approval in the "platform" environment.
#
#   1. still up, and DIGEST is still the recorded release
#   2. migration: new revision of shipsafe-migrate, run it, require exit code 0
#   3. roll API (canary, ADR-0008) and worker (rolling) to new revisions
#   4. wait until each new revision is PRIMARY and COMPLETED; fail at once on FAILED or on
#      a rollback (alarm, circuit breaker), which leaves the old revision PRIMARY
#   5. smoke test the public endpoint
#
# Each new service revision is the revision the service is RUNNING, with only the image
# changed and any FAULT_* settings removed (ADR-0008: never inherit a test revision).
set -euo pipefail

: "${DIGEST:?DIGEST must be set}"
: "${TAG:?TAG must be set}"
REGISTRY=699281550756.dkr.ecr.eu-west-2.amazonaws.com
IMAGE="${REGISTRY}/shipsafe@${DIGEST}"
CLUSTER=shipsafe
URL=https://shipsafe.regopsintelligence.com
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}

step() { echo "== $*"; }
fail() { echo "::error::$*"; echo "**Deploy failed:** $*" >> "$SUMMARY"; exit 1; }
param() { aws ssm get-parameter --name "$1" --query Parameter.Value --output text; }

# The revision a service is running now (after a rollback: the good one, not the family's
# latest, which may be a hand-registered test revision).
running_revision() {
  aws ecs describe-services --cluster "$CLUSTER" --services "$1" \
    --query 'services[0].taskDefinition' --output text
}

# Register a new revision from SOURCE (an ARN, or a family for its latest revision): every
# container's image replaced by IMAGE and every FAULT_* variable removed. Prints the ARN.
new_revision() {
  local source=$1 family tags
  family=${source##*/}; family=${family%%:*}
  aws ecs describe-task-definition --task-definition "$source" --include TAGS --output json > "td-${family}.json"
  jq --arg image "$IMAGE" '
    .taskDefinition
    | .containerDefinitions |= map(
        .image = $image
        | .environment = ((.environment // []) | map(select(.name | startswith("FAULT_") | not)))
      )
    | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities,
          .registeredAt, .registeredBy, .deregisteredAt)
  ' "td-${family}.json" > "td-${family}-new.json"
  tags=$(jq -c '.tags // []' "td-${family}.json")
  if [ "$tags" != "[]" ]; then
    jq --argjson tags "$tags" '. + {tags: $tags}' "td-${family}-new.json" > tmp.json
    mv tmp.json "td-${family}-new.json"
  fi
  aws ecs register-task-definition --cli-input-json "file://td-${family}-new.json" \
    --query taskDefinition.taskDefinitionArn --output text
}

step "1. preconditions"
status=$(aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text)
[ "$status" = "ACTIVE" ] || fail "cluster $CLUSTER is '$status', not ACTIVE"
recorded=$(param /shipsafe/release/image-digest)
[ "$recorded" = "$DIGEST" ] || fail "recorded release is $recorded, not $DIGEST (a newer release exists; deploy that)"
echo "deploying $TAG ($DIGEST)"

step "2. migration"
migrate_td=$(new_revision shipsafe-migrate)
echo "registered $migrate_td"
subnets=$(param /shipsafe/platform/private-subnet-ids)
sg=$(param /shipsafe/platform/migrate-security-group-id)
task=$(aws ecs run-task --cluster "$CLUSTER" --task-definition "$migrate_td" --launch-type FARGATE \
  --network-configuration "awsvpcConfiguration={subnets=[$subnets],securityGroups=[$sg],assignPublicIp=DISABLED}" \
  --query 'tasks[0].taskArn' --output text)
echo "migration task ${task##*/}"
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$task"
code=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" --query 'tasks[0].containers[0].exitCode' --output text)
aws logs filter-log-events --log-group-name /ecs/shipsafe/migrate \
  --log-stream-names "migrate/migrate/${task##*/}" --query 'events[].message' --output text | tr '\t' '\n' || true
[ "$code" = "0" ] || fail "migration exited with '$code': services not rolled"

step "3. roll out"
api_base=$(running_revision shipsafe-api)
worker_base=$(running_revision shipsafe-worker)
api_td=$(new_revision "$api_base")
worker_td=$(new_revision "$worker_base")
echo "registered $api_td (from ${api_base##*/})"
echo "registered $worker_td (from ${worker_base##*/})"
aws ecs update-service --cluster "$CLUSTER" --service shipsafe-api --task-definition "$api_td" --query 'service.serviceName' --output text
aws ecs update-service --cluster "$CLUSTER" --service shipsafe-worker --task-definition "$worker_td" --query 'service.serviceName' --output text
start=$(date +%s)

step "4. new revisions in service?"
# No "services-stable" waiter: a canary deploy (start-up, canary bake, full shift, final
# bake) outlasts its 10-minute limit. Poll for ECS's verdict instead. COMPLETED passes;
# FAILED, or the old revision back as PRIMARY (alarm or circuit-breaker rollback), fails.
# The API's deadline covers both bakes plus start-up; the worker is a rolling deploy.
API_DEADLINE_SECONDS=${API_DEADLINE_SECONDS:-1500}
WORKER_DEADLINE_SECONDS=${WORKER_DEADLINE_SECONDS:-600}
for spec in "shipsafe-api=$api_td=$API_DEADLINE_SECONDS" "shipsafe-worker=$worker_td=$WORKER_DEADLINE_SECONDS"; do
  IFS='=' read -r svc want limit <<<"$spec"
  last=""
  while :; do
    # shellcheck disable=SC2016 # backticks are JMESPath literals, not shell
    read -r got state < <(aws ecs describe-services --cluster "$CLUSTER" --services "$svc" \
      --query 'services[0].deployments[?status==`PRIMARY`] | [0].[taskDefinition,rolloutState]' --output text) || true
    elapsed=$(( $(date +%s) - start ))
    now="${got##*/} $state"
    [ "$now" != "$last" ] && echo "${elapsed}s $svc: $now"
    last=$now
    [ "$got" = "$want" ] || fail "$svc is running ${got##*/}, not ${want##*/}: rolled back (alarm or circuit breaker)"
    [ "$state" = "COMPLETED" ] && break
    [ "$state" = "FAILED" ] && fail "$svc rollout FAILED"
    [ "$elapsed" -lt "$limit" ] || fail "$svc rollout still $state after ${limit}s"
    sleep 15
  done
done
echo "completed after $(( $(date +%s) - start ))s"

step "5. smoke test"
for i in $(seq 1 10); do
  v=$(curl -fsS -m 5 "$URL/version" | jq -r .version)
  [ "$v" = "$TAG" ] || fail "/version returned '$v' on request $i, expected $TAG"
done
echo "/version = $TAG on 10 of 10 requests"
# The first request on a new task can wait for its first database connection, up to the
# pool's 25 s (M6C: 14.9 s, which outlasted the old 10 s here). Allow longer, retry once.
# (A retry after a client-side timeout may create a second echo job: harmless here.)
job=$(curl -fsS -m 40 --retry 1 --retry-all-errors -X POST "$URL/jobs" \
  -H 'content-type: application/json' \
  -d "{\"payload\":{\"op\":\"echo\",\"message\":\"deploy $TAG\"}}" | jq -r .job_id)
for i in $(seq 1 15); do
  s=$(curl -fsS -m 5 "$URL/jobs/$job" | jq -r .status)
  [ "$s" = "done" ] && break
  sleep 2
done
[ "$s" = "done" ] || fail "smoke job $job is '$s' after 30 s"
echo "smoke job $job: done"

{
  echo "### Deployed \`$TAG\`"
  echo ""
  echo "| | |"
  echo "|---|---|"
  echo "| Digest | \`$DIGEST\` |"
  echo "| Migration | exit 0 (\`${migrate_td##*/}\`) |"
  echo "| API | \`${api_td##*/}\` COMPLETED |"
  echo "| Worker | \`${worker_td##*/}\` COMPLETED |"
  echo "| Smoke | /version = \`$TAG\` 10/10; echo job done |"
} >> "$SUMMARY"

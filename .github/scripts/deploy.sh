#!/usr/bin/env bash
# Deploy a verified release to the running platform (ADR-0006). Run by the deploy job with
# the shipsafe-gha-deploy role, after approval in the "platform" environment.
#
#   1. still up, and DIGEST is still the recorded release
#   2. migration: new revision of shipsafe-migrate, run it, require exit code 0
#   3. roll API and worker to new revisions; wait until stable
#   4. wait until the new revisions are PRIMARY and COMPLETED (a circuit-breaker
#      rollback also ends "stable", on the old revision; FAILED fails at once)
#   5. smoke test the public endpoint
#
# Each new revision is the family's latest revision with only the image changed.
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

# Register a new revision of FAMILY: its latest revision with every container's image
# replaced by IMAGE. Prints the new revision's ARN.
new_revision() {
  local family=$1 tags
  aws ecs describe-task-definition --task-definition "$family" --include TAGS --output json > "td-${family}.json"
  jq --arg image "$IMAGE" '
    .taskDefinition
    | .containerDefinitions |= map(.image = $image)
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
api_td=$(new_revision shipsafe-api)
worker_td=$(new_revision shipsafe-worker)
echo "registered $api_td"
echo "registered $worker_td"
aws ecs update-service --cluster "$CLUSTER" --service shipsafe-api --task-definition "$api_td" --query 'service.serviceName' --output text
aws ecs update-service --cluster "$CLUSTER" --service shipsafe-worker --task-definition "$worker_td" --query 'service.serviceName' --output text
start=$(date +%s)
aws ecs wait services-stable --cluster "$CLUSTER" --services shipsafe-api shipsafe-worker
echo "stable after $(( $(date +%s) - start ))s"

step "4. new revisions in service?"
# "services-stable" can return before rolloutState reaches COMPLETED: in M5C the worker
# was still IN_PROGRESS when checked and COMPLETED shortly after. So wait for a verdict:
# COMPLETED passes; FAILED, or any other revision as PRIMARY (a rollback), fails at once.
ROLLOUT_WAIT_SECONDS=${ROLLOUT_WAIT_SECONDS:-300}
for pair in "shipsafe-api=$api_td" "shipsafe-worker=$worker_td"; do
  svc=${pair%%=*}; want=${pair#*=}
  deadline=$(( $(date +%s) + ROLLOUT_WAIT_SECONDS ))
  while :; do
    # shellcheck disable=SC2016 # backticks are JMESPath literals, not shell
    read -r got state < <(aws ecs describe-services --cluster "$CLUSTER" --services "$svc" \
      --query 'services[0].deployments[?status==`PRIMARY`] | [0].[taskDefinition,rolloutState]' --output text) || true
    echo "$svc: ${got##*/} $state"
    [ "$got" = "$want" ] || fail "$svc is running ${got##*/}, not ${want##*/}: the circuit breaker rolled back"
    [ "$state" = "COMPLETED" ] && break
    [ "$state" = "FAILED" ] && fail "$svc rollout FAILED"
    [ "$(date +%s)" -lt "$deadline" ] || fail "$svc rollout still $state after ${ROLLOUT_WAIT_SECONDS}s"
    sleep 10
  done
done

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

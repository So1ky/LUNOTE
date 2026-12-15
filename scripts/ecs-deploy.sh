#!/bin/sh
# ECS API 배포 — 이미지 태그만 바꾼 새 태스크 정의 리비전을 등록하고, 마이그레이션을 돌린 뒤 서비스를 갱신한다.
#   sh scripts/ecs-deploy.sh <staging|prod> <이미지 태그(git SHA)>
# GitHub Actions(deploy-api.yml)와 로컬이 같은 스크립트를 쓴다. 전제: aws CLI v2, jq, 자격 증명(환경 변수 또는 프로필).
# 마이그레이션이 실패하면 서비스는 건드리지 않는다. 롤백 = 이전 태그로 다시 실행.
set -eu

ENV=${1:?환경(staging|prod)}
TAG=${2:?이미지 태그(git SHA)}
case "$ENV" in staging | prod) ;; *) echo "환경은 staging 또는 prod: $ENV" >&2; exit 2 ;; esac

export AWS_REGION="${AWS_REGION:-ap-northeast-2}"
CLUSTER=lunote
REPO=lunote/api
SERVICE="api-$ENV"
API_FAMILY="lunote-api-$ENV"
MIGRATE_FAMILY="lunote-api-$ENV-migrate"
LOG_GROUP="/lunote/ecs/api-$ENV"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "== 1/4 이미지 확인: $REPO:$TAG"
if ! aws ecr describe-images --repository-name "$REPO" --image-ids imageTag="$TAG" >/dev/null 2>&1; then
  echo "중단: ECR에 $REPO:$TAG 가 없다" >&2
  exit 1
fi

# 패밀리의 최신 리비전에서 API 이미지의 태그만 바꿔 새 리비전을 등록하고 ARN을 출력한다.
# 골격(환경 변수·시크릿·역할·자원)은 Terraform이 등록한 최신 리비전을 그대로 따른다.
register() {
  family=$1
  aws ecs describe-task-definition --task-definition "$family" --query taskDefinition --output json |
    jq --arg repo "/$REPO:" --arg tag "$TAG" '
      .containerDefinitions |= map(if (.image | contains($repo)) then .image |= sub(":[^:/]+$"; ":" + $tag) else . end)
      | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities,
            .registeredAt, .registeredBy, .deregisteredAt)' >"$WORK/$family.json"
  if ! grep -q "$REPO:$TAG" "$WORK/$family.json"; then
    echo "중단: $family 에서 $REPO 이미지를 찾지 못했다" >&2
    exit 1
  fi
  aws ecs register-task-definition --cli-input-json "file://$WORK/$family.json" \
    --query taskDefinition.taskDefinitionArn --output text
}

echo "== 2/4 태스크 정의 등록"
MIGRATE_ARN=$(register "$MIGRATE_FAMILY")
API_ARN=$(register "$API_FAMILY")
echo "   $MIGRATE_ARN"
echo "   $API_ARN"

echo "== 3/4 마이그레이션"
aws ecs run-task --cluster "$CLUSTER" --task-definition "$MIGRATE_ARN" --launch-type EC2 \
  --started-by "deploy-$(printf '%s' "$TAG" | cut -c1-12)" --output json >"$WORK/run.json"
TASK_ARN=$(jq -r '.tasks[0].taskArn // empty' "$WORK/run.json")
if [ -z "$TASK_ARN" ]; then
  echo "중단: 마이그레이션 태스크를 띄우지 못했다" >&2
  jq -c '.failures' "$WORK/run.json" >&2
  exit 1
fi
TASK_ID=${TASK_ARN##*/}
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK_ARN"
aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" --output json >"$WORK/task.json"
EXIT_CODE=$(jq -r '.tasks[0].containers[0].exitCode // "none"' "$WORK/task.json")

# 로그 드라이버가 non-blocking이라 종료 직후에는 아직 안 올라왔을 수 있다 — 출력은 참고용이고 판정은 종료 코드로 한다
aws logs get-log-events --log-group-name "$LOG_GROUP" --log-stream-name "migrate/migrate/$TASK_ID" \
  --start-from-head --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n' | sed 's/^/   | /' || true

if [ "$EXIT_CODE" != "0" ]; then
  echo "중단: 마이그레이션 실패(종료 코드 $EXIT_CODE) — 서비스는 갱신하지 않았다" >&2
  jq -r '.tasks[0] | "   stoppedReason: \(.stoppedReason // "-")\n   container: \(.containers[0].reason // "-")"' "$WORK/task.json" >&2
  exit 1
fi
echo "   종료 코드 0"

echo "== 4/4 서비스 갱신: $SERVICE"
aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --task-definition "$API_ARN" \
  --query 'service.taskDefinition' --output text >/dev/null
aws ecs wait services-stable --cluster "$CLUSTER" --services "$SERVICE"

# 서킷 브레이커가 롤백하면 서비스는 "안정"이 되지만 태스크 정의가 이전 것으로 돌아가 있다
CURRENT=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].deployments[?status==`PRIMARY`]|[0].taskDefinition' --output text)
if [ "$CURRENT" != "$API_ARN" ]; then
  echo "실패: 배포가 롤백됐다 — 현재 $CURRENT" >&2
  aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].events[:5][].message' --output text | tr '\t' '\n' >&2
  exit 1
fi
echo "완료: $SERVICE → $REPO:$TAG"

#!/bin/sh
# ECS API 배포 — 배포 Lambda에 "이 태그를 배포하라"고 요청하고, 서비스가 새 리비전으로 안정될 때까지 지켜본다.
#   sh scripts/ecs-deploy.sh <staging|prod> <이미지 태그(git SHA)>
# GitHub Actions(deploy-api.yml)와 로컬이 같은 스크립트를 쓴다. 전제: aws CLI v2, jq, 자격 증명(환경 변수 또는 프로필).
# 태스크 정의 등록·마이그레이션·서비스 갱신은 Lambda(lunote-deploy-<env>)가 한다 — 호출하는 쪽은 태그만 정할 수 있다
# (infra/terraform/envs/prod/ecs-deploy.tf). 마이그레이션이 실패하면 서비스는 갱신되지 않는다. 롤백 = 이전 태그로 다시 실행.
set -eu

ENV=${1:?환경(staging|prod)}
TAG=${2:?이미지 태그(git SHA)}
case "$ENV" in staging | prod) ;; *) echo "환경은 staging 또는 prod: $ENV" >&2; exit 2 ;; esac
printf '%s' "$TAG" | grep -Eq '^[0-9a-f]{12,40}$' || { echo "태그는 git SHA(소문자 16진수 12~40자): $TAG" >&2; exit 2; }

export AWS_REGION="${AWS_REGION:-ap-northeast-2}"
# Lambda가 마이그레이션이 끝날 때까지 응답하지 않는다 — CLI가 시간 초과로 재시도해 배포가 두 번 돌지 않게 한다
export AWS_MAX_ATTEMPTS=1
CLUSTER=lunote
SERVICE="api-$ENV"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "== 1/2 배포 요청: $ENV ← $TAG (이미지 확인 → 태스크 정의 등록 → 마이그레이션 → 서비스 갱신)"
aws lambda invoke --function-name "lunote-deploy-$ENV" --payload "{\"tag\":\"$TAG\"}" \
  --cli-binary-format raw-in-base64-out --cli-read-timeout 660 --output json "$WORK/out.json" >"$WORK/meta.json"

if [ "$(jq -r '.FunctionError // empty' "$WORK/meta.json")" != "" ]; then
  echo "실패: 배포 Lambda 오류" >&2
  jq -r '.errorMessage // .' "$WORK/out.json" >&2
  exit 1
fi
API_ARN=$(jq -r '.taskDefinition' "$WORK/out.json")
echo "   마이그레이션 종료 코드 0, 새 리비전 $API_ARN"

echo "== 2/2 서비스 안정화 대기: $SERVICE"
# 서킷 브레이커가 롤백하면 PRIMARY 배포의 태스크 정의가 이전 것으로 돌아간다. 최대 15분 본다
n=0
while :; do
  STATE=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].deployments[?status==`PRIMARY`]|[0].[taskDefinition,rolloutState]' --output text)
  # shellcheck disable=SC2086 # 공백·탭으로 나뉜 두 값(태스크 정의 ARN, 상태)을 일부러 쪼갠다
  set -- $STATE
  CURRENT=${1:-}
  ROLLOUT=${2:-}
  if [ "$CURRENT" != "$API_ARN" ] || [ "$ROLLOUT" = "FAILED" ]; then
    echo "실패: 배포가 롤백됐다 — 현재 $CURRENT ($ROLLOUT)" >&2
    break
  fi
  if [ "$ROLLOUT" = "COMPLETED" ]; then
    echo "완료: $SERVICE → $TAG"
    exit 0
  fi
  n=$((n + 1))
  if [ "$n" -ge 90 ]; then
    echo "실패: 15분 안에 안정되지 않았다 — 현재 $ROLLOUT" >&2
    break
  fi
  sleep 10
done
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].events[:5][].message' --output text | tr '\t' '\n' >&2
exit 1

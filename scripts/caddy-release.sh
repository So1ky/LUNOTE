#!/bin/sh
# Caddy 이미지 수동 릴리스 — infra/caddy를 arm64로 빌드해 ECR lunote/caddy에 git SHA 태그로 push한다.
#   sh scripts/caddy-release.sh
# 전제: Docker Desktop(buildx), AWS 프로필 lunote, infra/caddy 워킹 트리 깨끗함(배포본 = 커밋 SHA 보장).
# 배포는 envs/prod/ecs.tf의 caddy 태그를 바꾸는 PR + terraform apply로 한다.
set -eu

export AWS_PROFILE=lunote AWS_REGION=ap-northeast-2
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REPO=lunote/caddy

if [ -n "$(git -C "$ROOT" status --porcelain -- infra/caddy)" ]; then
  echo "중단: infra/caddy에 커밋되지 않은 변경이 있다 — 배포본은 커밋 SHA와 같아야 한다" >&2
  exit 1
fi
TAG=$(git -C "$ROOT" rev-parse --short=12 HEAD)
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
REGISTRY="$ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com"
IMAGE="$REGISTRY/$REPO:$TAG"

# 불변 태그 — 같은 커밋을 다시 push하면 ECR이 거부한다
if aws ecr describe-images --repository-name "$REPO" --image-ids imageTag="$TAG" >/dev/null 2>&1; then
  echo "이미 push된 커밋: $IMAGE"
  exit 0
fi
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
# --provenance=false --sbom=false: ECR 기본 스캔이 OCI 인덱스를 지원하지 않는다(admin-web-release.sh와 같은 이유)
docker buildx build --platform linux/arm64 --provenance=false --sbom=false -t "$IMAGE" --push "$ROOT/infra/caddy"
echo "push 완료: $IMAGE"
echo "다음: infra/terraform/envs/prod/ecs.tf의 caddy 태그를 $TAG 로 바꾸고 apply"

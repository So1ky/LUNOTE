# ECS(EC2 한 대) — ARCHITECTURE §12 'EKS → ECS 전환'.
# 전환이 끝날 때까지 EKS와 병행한다. 이 파일은 DNS를 바꾸지 않는다(전환은 api-dns.tf에서 따로).

# API 앞단 Caddy 이미지(route53 플러그인 포함). CI 없음 — 사람이 scripts/caddy-release.sh로 push한다.
module "ecr_caddy" {
  source          = "../../modules/ecr"
  repository_name = "lunote/caddy"
}

# 관리자 웹 Tailscale 컨테이너 전용 OAuth 클라이언트(client_secret). 범위는 auth_keys, 태그는 tag:admin-web만.
# Operator용 클라이언트(lunote/shared/tailscale)는 tag:k8s 기기(관리 UI)도 만들 수 있어 컨테이너에 넣지 않는다.
# 그릇만 Terraform으로 만들고 값은 CLI로 넣는다.
resource "aws_secretsmanager_secret" "tailscale_admin_web" {
  name = "lunote/shared/tailscale-admin-web"
}

locals {
  # 태스크 정의 골격에 넣는 이미지 태그(git SHA). API는 배포 파이프라인이 새 리비전으로 태그만 바꾸므로
  # 여기 값은 "처음 띄울 때의 태그"다. RDS CA가 들어간 이미지(apps/api/Dockerfile)여야 DB에 붙는다.
  ecs_image_tags = {
    caddy       = "a5fec85403f3" # scripts/caddy-release.sh가 push한 태그
    admin_web   = "1371a1f513ec"
    api_staging = "5330e8485dea" # RDS CA가 들어간 첫 이미지
    api_prod    = "5330e8485dea"
  }

  # k8s ConfigMap api-config에서 옮긴 값(비밀 아님). 달라진 것: 트레이스 내보내기를 끈다(Tempo 폐기).
  ecs_api_env_common = {
    NODE_ENV                     = "production"
    HOST                         = "0.0.0.0"
    PORT                         = "3000"
    LOG_LEVEL                    = "info"
    S3_REGION                    = "ap-northeast-2"
    SMTP_HOST                    = "smtp-relay.brevo.com"
    SMTP_PORT                    = "587"
    BANK_TRANSFER_BANK_NAME      = "KB Kookmin Bank (국민은행)"
    BANK_TRANSFER_ACCOUNT_NUMBER = "290301-04-112936"
    BANK_TRANSFER_ACCOUNT_HOLDER = "주식회사 루노테 (Lunote Inc.)"
    OTEL_SERVICE_NAME            = "lunote-api"
    OTEL_TRACES_EXPORTER         = "none"
    GOOGLE_WEB_CLIENT_ID         = "786866774491-390g35n6o1g1op6huo949v84cn75ibhp.apps.googleusercontent.com"
    APPLE_TEAM_ID                = "R8529642F3"
    APPLE_KEY_ID                 = "7MC6QTSKKW"
  }

  # lunote/<env>/app 시크릿에서 환경 변수로 넣는 JSON 키. ESO는 전체 키를 통째로 넣었지만 ECS는 키마다 적는다
  # — 시크릿에 키를 추가하면 여기에도 추가해야 한다. 없는 키를 적으면 태스크가 뜨지 않는다.
  ecs_api_secret_keys = [
    "DATABASE_URL",
    "JWT_SECRET",
    "PORTONE_API_SECRET",
    "PORTONE_WEBHOOK_SECRET",
    "PORTONE_STORE_ID",
    "PORTONE_PAYPAL_CHANNEL_KEY",
    "SMTP_USER",
    "SMTP_PASS",
    "MAIL_FROM",
    "SENTRY_DSN",
    "APPLE_PRIVATE_KEY",
  ]
}

module "ecs_host" {
  source = "../../modules/ecs-host"

  name                  = "lunote"
  vpc_id                = module.vpc.vpc_id
  subnet_id             = module.vpc.public_subnet_ids[0]
  app_security_group_id = aws_security_group.app.id

  zone_id        = aws_route53_zone.main.zone_id
  acme_hostnames = ["api.${local.domain}", "api-staging.${local.domain}"]

  images = {
    caddy     = "${module.ecr_caddy.repository_url}:${local.ecs_image_tags.caddy}"
    admin_web = "${module.ecr_admin_web.repository_url}:${local.ecs_image_tags.admin_web}"
  }

  api = {
    staging = {
      image              = "${module.ecr.repository_url}:${local.ecs_image_tags.api_staging}"
      host_port          = 3001
      desired_count      = 1
      memory             = 384
      memory_reservation = 192
      log_retention_days = 7
      task_role_arn      = aws_iam_role.api["staging"].arn
      environment = merge(local.ecs_api_env_common, {
        S3_BUCKET                = module.attachments_staging.bucket
        CORS_ORIGINS             = "https://admin-staging.lunoteapp.com"
        SENTRY_ENVIRONMENT       = "staging"
        OTEL_RESOURCE_ATTRIBUTES = "deployment.environment=staging"
        REDIS_URL                = "redis://redis:6379" # 같은 태스크의 Redis 컨테이너(link)
      })
      app_secret_arn    = aws_secretsmanager_secret.app_staging.arn
      secret_keys       = local.ecs_api_secret_keys
      extra_secrets     = {}
      extra_secret_arns = []
      local_redis       = true
    }

    prod = {
      image              = "${module.ecr.repository_url}:${local.ecs_image_tags.api_prod}"
      host_port          = 3000
      desired_count      = 0 # prod 기동은 알람 이전과 함께 다음 단계에서 올린다
      memory             = 512
      memory_reservation = 256
      log_retention_days = 30
      task_role_arn      = aws_iam_role.api["prod"].arn
      environment = merge(local.ecs_api_env_common, {
        S3_BUCKET                = module.attachments_prod.bucket
        CORS_ORIGINS             = "https://admin.tail3e8320.ts.net"
        SENTRY_ENVIRONMENT       = "prod"
        OTEL_RESOURCE_ATTRIBUTES = "deployment.environment=prod"
      })
      app_secret_arn    = aws_secretsmanager_secret.app_prod.arn
      secret_keys       = local.ecs_api_secret_keys
      extra_secrets     = { REDIS_URL = "${aws_secretsmanager_secret.redis.arn}:REDIS_URL_DB0::" }
      extra_secret_arns = [aws_secretsmanager_secret.redis.arn]
      local_redis       = false
    }
  }

  tailscale = {
    secret_arn = aws_secretsmanager_secret.tailscale_admin_web.arn
    # EKS 쪽 프록시가 `admin`을 쓰는 동안은 임시 이름 — 관리자 웹 이전 때 `admin`으로 바꾼다
    hostname = "admin-ecs"
    tag      = "tag:admin-web"
  }
}

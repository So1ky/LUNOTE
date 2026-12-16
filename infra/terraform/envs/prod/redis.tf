# ElastiCache AUTH 토큰 제약: 특수문자 제한적 — 영숫자만 사용
resource "random_password" "redis_auth" {
  length  = 40
  special = false
}

module "redis" {
  count = var.paused ? 0 : 1

  source     = "../../modules/elasticache"
  name       = "lunote"
  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnet_ids

  ingress_security_group_ids = { app = aws_security_group.app.id, bastion = aws_security_group.bastion.id }
  auth_token                 = random_password.redis_auth.result
}

moved {
  from = module.redis
  to   = module.redis[0]
}

# prod 전용 (2026-10-06 — staging은 클러스터 내 Redis). 이름의 shared는 생성 당시의 것이다.
# prod ExternalSecret 템플릿이 논리 DB 번호 /0을 붙인다.
resource "aws_secretsmanager_secret" "redis" {
  name = "lunote/shared/redis"
}

# 정지 모드에서는 Terraform 관리에서만 뺀다 — provider는 AWSCURRENT 버전을 지우지 않아 마지막 값이 시크릿에 그대로 남는다.
# 켤 때 다시 쓴다(복제 그룹 ID가 같아 주소도 보통 같다).
resource "aws_secretsmanager_secret_version" "redis" {
  count = var.paused ? 0 : 1

  secret_id = aws_secretsmanager_secret.redis.id
  secret_string = jsonencode({
    REDIS_URL = "rediss://default:${random_password.redis_auth.result}@${module.redis[0].endpoint}:6379"
    # ECS 태스크 정의는 시크릿 값을 가공할 수 없어, 논리 DB 번호(/0)까지 붙인 값을 따로 둔다
    REDIS_URL_DB0 = "rediss://default:${random_password.redis_auth.result}@${module.redis[0].endpoint}:6379/0"
  })
}

moved {
  from = aws_secretsmanager_secret_version.redis
  to   = aws_secretsmanager_secret_version.redis[0]
}

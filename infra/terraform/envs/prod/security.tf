# ECS 호스트가 다는 SG — RDS/Redis 인그레스는 전부 이 SG를 참조한다 (SG 참조 방식만, CIDR 개방 없음).
# description은 EKS 시절 문구 그대로 둔다 — 바꾸면 SG가 교체되고 데이터 계층 규칙이 함께 끊긴다.
resource "aws_security_group" "app" {
  name        = "lunote-app"
  description = "Workloads needing data-layer access (EKS nodes attach this)"
  vpc_id      = module.vpc.vpc_id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "lunote-app"
  }
}

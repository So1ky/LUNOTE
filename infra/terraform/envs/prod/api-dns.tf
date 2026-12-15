# ECS 호스트로 가는 이름 — ALB 없이 Elastic IP를 직접 가리킨다 (ARCHITECTURE §12 'EKS → ECS 전환').
# TTL 60초.
resource "aws_route53_record" "api_ecs" {
  for_each = toset(["api", "api-staging"])

  zone_id = aws_route53_zone.main.zone_id
  name    = "${each.key}.${local.domain}"
  type    = "A"
  ttl     = 60
  records = [module.ecs_host.public_ip]
}

# 레코드를 지웠다 다시 만들지 않고 제자리에서 바꾼다(지우는 순간 이름이 풀리지 않는 구간이 생긴다)
moved {
  from = aws_route53_record.api["api-staging"]
  to   = aws_route53_record.api_ecs["api-staging"]
}

moved {
  from = aws_route53_record.api["api"]
  to   = aws_route53_record.api_ecs["api"]
}

# ALB용 와일드카드 인증서의 검증 레코드. CloudFront용 인증서(static-site.tf)와 같은 CNAME을 함께 쓰고 있었다
# — 레코드는 지우지 않고 Terraform 관리에서만 뺀다(그쪽 리소스가 계속 관리한다).
removed {
  from = aws_route53_record.api_cert_validation

  lifecycle {
    destroy = false
  }
}

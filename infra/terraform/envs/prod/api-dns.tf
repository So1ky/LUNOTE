# API용 ALB 인증서 — 서울 리전 와일드카드 1장 (스펙 §1). Ingress가 호스트명으로 자동 탐색한다.
# (CloudFront용 인증서는 us-east-1에 별도 — static-site.tf)
resource "aws_acm_certificate" "api" {
  domain_name       = "*.${local.domain}"
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

locals {
  # for_each 키는 plan 시점에 알 수 있어야 하므로 도메인명을 정적 키로 사용 (static-site.tf와 같은 방식)
  api_cert_validation = {
    for dvo in aws_acm_certificate.api.domain_validation_options : dvo.domain_name => dvo
  }
}

resource "aws_route53_record" "api_cert_validation" {
  for_each = toset(["*.${local.domain}"])

  zone_id = aws_route53_zone.main.zone_id
  name    = local.api_cert_validation[each.value].resource_record_name
  type    = local.api_cert_validation[each.value].resource_record_type
  records = [local.api_cert_validation[each.value].resource_record_value]
  ttl     = 300
  # 와일드카드의 검증 CNAME은 apex 인증서(static-site.tf)의 것과 같은 레코드다
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "api" {
  certificate_arn         = aws_acm_certificate.api.arn
  validation_record_fqdns = [for r in aws_route53_record.api_cert_validation : r.fqdn]
}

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

# ECS 호스트로 가는 이름 — ALB 없이 Elastic IP를 직접 가리킨다 (ARCHITECTURE §4).
# TTL 60초.
resource "aws_route53_record" "api_ecs" {
  for_each = toset(["api", "api-staging"])

  zone_id = aws_route53_zone.main.zone_id
  name    = "${each.key}.${local.domain}"
  type    = "A"
  ttl     = 60
  records = [module.ecs_host.public_ip]
}

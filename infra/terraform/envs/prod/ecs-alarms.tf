# ECS prod 알람 — Prometheus·Grafana 규칙(infra/k8s/platform/monitoring-config)을 CloudWatch로 옮긴 것.
# ALB·Prometheus 지표가 없으므로 API 지표는 요청 로그(pino JSON)에 지표 필터를 걸어 만든다.
# staging에는 걸지 않는다 — 스캐너·수동 호출로 오탐만 는다.

locals {
  alarm_namespace = "Lunote/Api"

  # 로그 지표 필터. 한 지표에 필터를 여러 개 걸 수 있다(키 = 필터 이름, metric = 지표 이름).
  log_metric_filters = {
    api-prod-5xx = {
      metric    = "api-prod-5xx"
      log_group = module.ecs_host.api_log_group_names["prod"]
      # DB가 죽으면 Caddy 헬스체크(/health, 2초 간격)가 503이 되어 여기에 잡힌다 — 의도한 동작
      pattern = "{ $.res.statusCode >= 500 }"
    }
    api-prod-slow = {
      metric    = "api-prod-slow"
      log_group = module.ecs_host.api_log_group_names["prod"]
      pattern   = "{ $.responseTime >= 3000 && $.req.url != \"/health\" }"
    }
    # 금액·통화 불일치(payments.service.ts '결제 불일치')와 문의 상태 불일치('QUOTED가 아님')
    api-prod-payment-mismatch = {
      metric    = "api-prod-payment-mismatch"
      log_group = module.ecs_host.api_log_group_names["prod"]
      pattern   = "?\"결제 불일치\" ?\"QUOTED가 아님\""
    }
    # 서명 실패·webhook-id 누락(401), 처리 중 예외(500)는 응답 코드로 잡는다
    api-prod-webhook-failure-status = {
      metric    = "api-prod-webhook-failure"
      log_group = module.ecs_host.api_log_group_names["prod"]
      pattern   = "{ $.req.url = \"/payments/portone/webhook\" && $.res.statusCode >= 400 }"
    }
    # DB에 없는 결제의 웹훅은 200으로 응답하므로 로그 문구로 잡는다
    api-prod-webhook-failure-unknown = {
      metric    = "api-prod-webhook-failure"
      log_group = module.ecs_host.api_log_group_names["prod"]
      pattern   = "\"알 수 없는 결제의 웹훅\""
    }
    # 인증서 발급·갱신 실패. 만료를 미리 아는 수단은 이것뿐이다 — Route53 HTTPS 상태 검사는 인증서를 검증하지 않는다
    caddy-tls-error = {
      metric    = "caddy-tls-error"
      log_group = module.ecs_host.caddy_log_group_name
      pattern   = "{ $.level = \"error\" && $.logger = \"tls*\" }"
    }
  }

  # 로그 지표 알람(5분 합). 건수형이라 OK 알림은 "집계 창이 지났다"는 뜻일 뿐이어서 보내지 않는다.
  log_metric_alarms = {
    api-prod-5xx = {
      threshold   = 5 # 요청 몇 건 실패로 울리지 않게 — Prometheus 규칙의 "5분에 5건 이상"과 같다
      description = "prod API 5xx가 5분에 5건 이상 — 로그 그룹 /lunote/ecs/api-prod, Sentry, RDS 상태 확인"
    }
    api-prod-slow = {
      threshold   = 5
      description = "prod API 3초 이상 걸린 요청이 5분에 5건 이상 — 호스트 CPU, DB 커넥션 풀(P2028) 확인"
    }
    api-prod-payment-mismatch = {
      threshold   = 1
      description = "결제 불일치 — 돈은 들어왔는데 청구와 다르다. 관리자 알림·Sentry·DB failReason 확인"
    }
    api-prod-webhook-failure = {
      threshold   = 1
      description = "PortOne 웹훅 처리 실패 — 401은 서명·헤더 문제(시크릿 불일치 또는 외부 호출), 500은 처리 예외(재전송 중), '알 수 없는 결제'는 DB에 없는 결제"
    }
    caddy-tls-error = {
      threshold   = 1
      description = "Caddy 인증서 발급·갱신 오류 — 로그 그룹 /lunote/ecs/caddy 확인. 만료 30일 전부터 갱신을 시도하므로 바로 끊기지는 않는다"
    }
  }
}

resource "aws_cloudwatch_log_metric_filter" "ecs" {
  for_each = local.log_metric_filters

  name           = each.key
  log_group_name = each.value.log_group
  pattern        = each.value.pattern

  metric_transformation {
    namespace = local.alarm_namespace
    name      = each.value.metric
    value     = "1"
  }
}

resource "aws_cloudwatch_metric_alarm" "ecs_log" {
  for_each = local.log_metric_alarms

  alarm_name        = "lunote-${each.key}"
  alarm_description = each.value.description

  namespace   = local.alarm_namespace
  metric_name = each.key
  statistic   = "Sum"
  period      = 300

  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = each.value.threshold
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching" # 해당 로그가 없으면 지표 자체가 없다

  alarm_actions = [aws_sns_topic.alerts.arn]

  depends_on = [aws_cloudwatch_log_metric_filter.ecs]
}

# --- 바깥에서 보는 감시 ---
# 호스트가 통째로 죽으면 로그 기반 알람은 울리지 않는다. DNS가 아니라 Elastic IP를 직접 본다.
# 정지 모드에서는 상태 검사와 "데이터 없음 = 장애"로 보는 알람 두 개를 두지 않는다(내려간 동안 계속 울린다).
resource "aws_route53_health_check" "api_prod" {
  count = var.paused ? 0 : 1

  type              = "HTTPS"
  ip_address        = module.ecs_host.public_ip
  fqdn              = "api.${local.domain}" # Host 헤더와 SNI
  port              = 443
  resource_path     = "/health"
  enable_sni        = true
  request_interval  = 30
  failure_threshold = 3
  # 리전마다 검사기 여러 대가 각자 30초에 한 번씩 부른다 — 요청 로그가 늘지 않게 최소(3곳)로 둔다
  regions = ["ap-northeast-1", "ap-southeast-1", "us-west-2"]

  tags = { Name = "lunote-api-prod" }
}

resource "aws_cloudwatch_metric_alarm" "api_prod_unreachable" {
  count    = var.paused ? 0 : 1
  provider = aws.us_east_1

  alarm_name        = "lunote-api-prod-unreachable"
  alarm_description = "바깥에서 ECS 호스트의 prod API /health가 실패한다 — 호스트(EC2 상태 검사), caddy·api-prod 서비스, RDS 순으로 확인"

  namespace   = "AWS/Route53"
  metric_name = "HealthCheckStatus"
  dimensions  = { HealthCheckId = aws_route53_health_check.api_prod[0].id }
  statistic   = "Minimum"
  period      = 60

  comparison_operator = "LessThanThreshold"
  threshold           = 1
  evaluation_periods  = 2
  treat_missing_data  = "breaching"

  alarm_actions = [aws_sns_topic.alerts_us_east_1.arn]
  ok_actions    = [aws_sns_topic.alerts_us_east_1.arn]
}

resource "aws_cloudwatch_metric_alarm" "ecs_host_status" {
  count = var.paused ? 0 : 1

  alarm_name        = "lunote-ecs-host-status"
  alarm_description = "ECS 호스트 EC2 상태 검사 실패 — 서비스 전체가 이 한 대에 있다. 하드웨어 문제는 EC2가, OS 멈춤은 lunote-ecs-host-reboot 알람이 자동으로 처리한다. 복구되지 않으면 인스턴스 중지·시작"

  namespace   = "AWS/EC2"
  metric_name = "StatusCheckFailed"
  dimensions  = { InstanceId = module.ecs_host.instance_id }
  statistic   = "Maximum"
  period      = 60

  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 2
  treat_missing_data  = "breaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# OS가 멈춘 경우(메모리 고갈 등)는 EC2 기본 자동 복구 대상이 아니다(그쪽은 하드웨어·호스트 문제만) — 3분 지속되면 재부팅한다.
# 지표가 없을 때(인스턴스 중지·교체 중)는 재부팅하지 않도록 missing으로 둔다. 알림은 위 알람이 맡는다.
resource "aws_cloudwatch_metric_alarm" "ecs_host_reboot" {
  alarm_name        = "lunote-ecs-host-reboot"
  alarm_description = "ECS 호스트 인스턴스 상태 검사가 3분째 실패 — 자동 재부팅"

  namespace   = "AWS/EC2"
  metric_name = "StatusCheckFailed_Instance"
  dimensions  = { InstanceId = module.ecs_host.instance_id }
  statistic   = "Maximum"
  period      = 60

  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 3
  treat_missing_data  = "missing"

  alarm_actions = ["arn:aws:automate:ap-northeast-2:ec2:reboot"]
}

# --- RDS (Grafana 규칙 grafana-alert-rules-rds.yaml과 같은 임계치) ---

resource "aws_cloudwatch_metric_alarm" "rds_low_storage" {
  alarm_name        = "lunote-rds-low-storage"
  alarm_description = "RDS lunote 여유 스토리지 2GiB 미만 — 자동 확장(50GiB) 한도와 느린 쿼리·로그 적재 확인"

  namespace   = "AWS/RDS"
  metric_name = "FreeStorageSpace"
  dimensions  = { DBInstanceIdentifier = "lunote" }
  statistic   = "Average"
  period      = 300

  comparison_operator = "LessThanThreshold"
  threshold           = 2 * 1024 * 1024 * 1024
  evaluation_periods  = 2
  treat_missing_data  = "missing"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "rds_high_connections" {
  alarm_name        = "lunote-rds-high-connections"
  alarm_description = "RDS lunote 커넥션 80 초과 — 인스턴스 수×Prisma 풀 크기 확인(max_connections ≈112)"

  namespace   = "AWS/RDS"
  metric_name = "DatabaseConnections"
  dimensions  = { DBInstanceIdentifier = "lunote" }
  statistic   = "Average"
  period      = 300

  comparison_operator = "GreaterThanThreshold"
  threshold           = 80
  evaluation_periods  = 1
  treat_missing_data  = "missing"

  alarm_actions = [aws_sns_topic.alerts.arn]
  ok_actions    = [aws_sns_topic.alerts.arn]
}

# --- 로그 수집량 ---
# 평소 시간당 약 2.5MB(대부분 2초 간격 /health 요청 로그). 오류 반복·스캔 폭주로 로그 요금이 새는 것을 잡는다.
resource "aws_cloudwatch_metric_alarm" "api_prod_log_volume" {
  alarm_name        = "lunote-api-prod-log-volume"
  alarm_description = "prod API 로그 수집량이 한 시간에 30MB를 넘었다(평소 약 2.5MB) — 반복되는 오류 로그나 요청 폭주 확인"

  namespace   = "AWS/Logs"
  metric_name = "IncomingBytes"
  dimensions  = { LogGroupName = module.ecs_host.api_log_group_names["prod"] }
  statistic   = "Sum"
  period      = 3600

  comparison_operator = "GreaterThanThreshold"
  threshold           = 30 * 1024 * 1024
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

moved {
  from = aws_route53_health_check.api_prod
  to   = aws_route53_health_check.api_prod[0]
}

moved {
  from = aws_cloudwatch_metric_alarm.api_prod_unreachable
  to   = aws_cloudwatch_metric_alarm.api_prod_unreachable[0]
}

moved {
  from = aws_cloudwatch_metric_alarm.ecs_host_status
  to   = aws_cloudwatch_metric_alarm.ecs_host_status[0]
}

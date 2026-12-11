# 일일 비용 알림 — EventBridge Scheduler(매일 21:00 KST) → Lambda → Cost Explorer 조회 → 디스코드.
# 클러스터 밖에 둔다: EKS·NAT 상태와 무관하게 돌고, 컴퓨트 전환(ECS) 때 다시 만들 필요가 없다.

resource "aws_secretsmanager_secret" "cost_report" {
  name = "lunote/shared/cost-report" # webhook-url — 비용 전용 디스코드 채널 웹훅. 값은 CLI로만 주입
}

# ---- Lambda ----
data "archive_file" "cost_report" {
  type        = "zip"
  source_file = "${path.module}/lambda/cost_report.py"
  output_path = "${path.module}/.terraform/cost_report.zip" # .terraform/은 gitignore 대상
}

data "aws_iam_policy_document" "cost_report_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cost_report" {
  name               = "lunote-cost-report"
  assume_role_policy = data.aws_iam_policy_document.cost_report_assume.json
}

data "aws_iam_policy_document" "cost_report" {
  # Cost Explorer는 리소스 단위 권한을 지원하지 않는다.
  statement {
    actions   = ["ce:GetCostAndUsage"]
    resources = ["*"]
  }
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.cost_report.arn]
  }
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.cost_report.arn}:*"]
  }
}

resource "aws_iam_role_policy" "cost_report" {
  name   = "cost-report"
  role   = aws_iam_role.cost_report.id
  policy = data.aws_iam_policy_document.cost_report.json
}

resource "aws_cloudwatch_log_group" "cost_report" {
  name              = "/aws/lambda/lunote-cost-report"
  retention_in_days = 14
}

resource "aws_lambda_function" "cost_report" {
  function_name = "lunote-cost-report"
  role          = aws_iam_role.cost_report.arn
  runtime       = "python3.13"
  architectures = ["arm64"]
  handler       = "cost_report.handler"
  timeout       = 30

  filename         = data.archive_file.cost_report.output_path
  source_code_hash = data.archive_file.cost_report.output_base64sha256

  environment {
    variables = {
      WEBHOOK_SECRET_ID = aws_secretsmanager_secret.cost_report.name
    }
  }

  depends_on = [aws_cloudwatch_log_group.cost_report]
}

# ---- 스케줄 ----
data "aws_iam_policy_document" "cost_report_scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cost_report_scheduler" {
  name               = "lunote-cost-report-scheduler"
  assume_role_policy = data.aws_iam_policy_document.cost_report_scheduler_assume.json
}

data "aws_iam_policy_document" "cost_report_scheduler" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.cost_report.arn]
  }
}

resource "aws_iam_role_policy" "cost_report_scheduler" {
  name   = "invoke"
  role   = aws_iam_role.cost_report_scheduler.id
  policy = data.aws_iam_policy_document.cost_report_scheduler.json
}

# 21:00 KST = 전날(UTC) 마감 12시간 뒤. 집계가 덜 붙어 낮게 찍히면 시각을 늦춘다(16시간 뒤 완료는 2026-12-12 실측).
resource "aws_scheduler_schedule" "cost_report" {
  name                         = "lunote-cost-report"
  schedule_expression          = "cron(0 21 * * ? *)"
  schedule_expression_timezone = "Asia/Seoul"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.cost_report.arn
    role_arn = aws_iam_role.cost_report_scheduler.arn
  }
}

# 하루 한 번 도는 함수라 실패하면 그날 알림이 조용히 빠진다 — 이메일로 알린다.
resource "aws_cloudwatch_metric_alarm" "cost_report_errors" {
  alarm_name        = "lunote-cost-report-errors"
  alarm_description = "일일 비용 알림 Lambda 실패 — 로그 그룹 /aws/lambda/lunote-cost-report 확인"

  namespace   = "AWS/Lambda"
  metric_name = "Errors"
  dimensions  = { FunctionName = aws_lambda_function.cost_report.function_name }
  statistic   = "Sum"
  period      = 300

  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

# ---- 비용 할당 태그 ----
# 활성화한 뒤의 비용부터 태그별로 나뉜다(반영까지 최대 24시간). 알림에 EC2 역할(코어 노드·스팟 노드·NAT)을
# 붙이기 위한 준비 — 데이터가 쌓이면 Lambda에서 태그별 조회를 추가한다.
resource "aws_ce_cost_allocation_tag" "cost_report" {
  for_each = toset(["eks:nodegroup-name", "karpenter.sh/nodepool", "Name"])

  tag_key = each.value
  status  = "Active"
}

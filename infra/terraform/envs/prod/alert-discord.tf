# 알람 전달기 — SNS lunote-alerts → Lambda → 디스코드. 이메일 구독(alerts.tf)과 나란히 붙는다.
# 웹훅은 Alertmanager가 쓰던 채널(lunote/shared/alertmanager)을 그대로 읽는다 — 코드는 lambda/alert_discord.py.

# 디스코드 알림 채널 웹훅(webhook-url). Alertmanager와 함께 쓰다가 전달기가 물려받는다 — EKS 철거 때 지우지 않는다.
resource "aws_secretsmanager_secret" "alertmanager" {
  name = "lunote/shared/alertmanager"
}

# Route53 상태 검사 지표는 us-east-1에만 생기고, 알람은 같은 리전의 토픽으로만 보낼 수 있다.
resource "aws_sns_topic" "alerts_us_east_1" {
  provider = aws.us_east_1

  name = "lunote-alerts"
}

# apply 뒤 확인 메일의 링크를 눌러야 활성화된다(서울 토픽과 별개의 구독).
resource "aws_sns_topic_subscription" "alerts_us_east_1_email" {
  provider = aws.us_east_1
  count    = var.alert_email == null ? 0 : 1

  topic_arn = aws_sns_topic.alerts_us_east_1.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  alert_topic_arns = {
    seoul     = aws_sns_topic.alerts.arn
    us_east_1 = aws_sns_topic.alerts_us_east_1.arn
  }
}

data "archive_file" "alert_discord" {
  type        = "zip"
  source_file = "${path.module}/lambda/alert_discord.py"
  output_path = "${path.module}/.terraform/alert_discord.zip" # .terraform/은 gitignore 대상
}

data "aws_iam_policy_document" "alert_discord_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "alert_discord" {
  name               = "lunote-alert-discord"
  assume_role_policy = data.aws_iam_policy_document.alert_discord_assume.json
}

data "aws_iam_policy_document" "alert_discord" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_secretsmanager_secret.alertmanager.arn]
  }
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.alert_discord.arn}:*"]
  }
}

resource "aws_iam_role_policy" "alert_discord" {
  name   = "alert-discord"
  role   = aws_iam_role.alert_discord.id
  policy = data.aws_iam_policy_document.alert_discord.json
}

resource "aws_cloudwatch_log_group" "alert_discord" {
  name              = "/aws/lambda/lunote-alert-discord"
  retention_in_days = 14
}

resource "aws_lambda_function" "alert_discord" {
  function_name = "lunote-alert-discord"
  role          = aws_iam_role.alert_discord.arn
  runtime       = "python3.13"
  architectures = ["arm64"]
  handler       = "alert_discord.handler"
  timeout       = 30

  filename         = data.archive_file.alert_discord.output_path
  source_code_hash = data.archive_file.alert_discord.output_base64sha256

  environment {
    variables = {
      WEBHOOK_SECRET_ID = aws_secretsmanager_secret.alertmanager.name
    }
  }

  depends_on = [aws_cloudwatch_log_group.alert_discord]
}

resource "aws_lambda_permission" "alert_discord" {
  for_each = local.alert_topic_arns

  statement_id  = "sns-${each.key}"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.alert_discord.function_name
  principal     = "sns.amazonaws.com"
  source_arn    = each.value
}

resource "aws_sns_topic_subscription" "alert_discord" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.alert_discord.arn

  depends_on = [aws_lambda_permission.alert_discord]
}

# 구독은 토픽과 같은 리전에 만든다(함수는 서울에 있어도 된다).
resource "aws_sns_topic_subscription" "alert_discord_us_east_1" {
  provider = aws.us_east_1

  topic_arn = aws_sns_topic.alerts_us_east_1.arn
  protocol  = "lambda"
  endpoint  = aws_lambda_function.alert_discord.arn

  depends_on = [aws_lambda_permission.alert_discord]
}

# 전달기가 실패하면 디스코드에는 아무것도 안 온다 — 이 알람은 이메일로 받는 것이 목적이다.
resource "aws_cloudwatch_metric_alarm" "alert_discord_errors" {
  alarm_name        = "lunote-alert-discord-errors"
  alarm_description = "알람 디스코드 전달기 Lambda 실패 — 로그 그룹 /aws/lambda/lunote-alert-discord 확인. 알람 자체는 이메일로 계속 온다"

  namespace   = "AWS/Lambda"
  metric_name = "Errors"
  dimensions  = { FunctionName = aws_lambda_function.alert_discord.function_name }
  statistic   = "Sum"
  period      = 300

  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"

  alarm_actions = [aws_sns_topic.alerts.arn]
}

# 배포 Lambda — CI의 "이 태그를 배포하라"는 요청을 받아 태스크 정의 등록·마이그레이션·서비스 갱신을 한다.
# 환경별로 함수와 역할을 나눈다: staging 함수는 staging 역할만 태스크 정의에 넣을 수 있다(iam:PassRole).
# 원본은 Terraform이 등록한 리비전(환경 변수의 ARN)이고 함수는 이미지 태그만 바꾼다 — 코드는 lambda/ecs_deploy.py.

data "archive_file" "ecs_deploy" {
  type        = "zip"
  source_file = "${path.module}/lambda/ecs_deploy.py"
  output_path = "${path.module}/.terraform/ecs_deploy.zip" # .terraform/은 gitignore 대상
}

data "aws_iam_policy_document" "ecs_deploy_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_log_group" "ecs_deploy" {
  for_each = local.gha_envs

  name              = "/aws/lambda/lunote-deploy-${each.key}"
  retention_in_days = 30
}

data "aws_iam_policy_document" "ecs_deploy" {
  for_each = local.gha_envs

  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.ecs_deploy[each.key].arn}:*"]
  }

  statement {
    actions   = ["ecr:DescribeImages"]
    resources = [module.ecr.repository_arn]
  }

  # 리소스 단위로 좁힐 수 없는 액션. 등록한 정의에 넣을 수 있는 역할은 아래 PassRole이 정한다
  statement {
    actions   = ["ecs:RegisterTaskDefinition", "ecs:DescribeTaskDefinition"]
    resources = ["*"]
  }

  statement {
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.api[each.key].arn, module.ecs_host.execution_role_arns["api-${each.key}"]]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  statement {
    actions   = ["ecs:RunTask"]
    resources = ["${local.ecs_arn_prefix}:task-definition/lunote-api-${each.key}-migrate:*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [module.ecs_host.cluster_arn]
    }
  }

  statement {
    actions   = ["ecs:DescribeTasks"]
    resources = ["${local.ecs_arn_prefix}:task/${module.ecs_host.cluster_name}/*"]
  }

  # 제한 시간을 넘긴 마이그레이션 태스크 중지. 태스크 단위로는 좁힐 수 없어(태스크 ID는 실행 때 정해진다) 클러스터로 한정한다
  # — 함수 코드는 자기가 띄운 태스크만 중지한다
  statement {
    actions   = ["ecs:StopTask"]
    resources = ["${local.ecs_arn_prefix}:task/${module.ecs_host.cluster_name}/*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [module.ecs_host.cluster_arn]
    }
  }

  statement {
    actions   = ["ecs:UpdateService"]
    resources = ["${local.ecs_arn_prefix}:service/${module.ecs_host.cluster_name}/api-${each.key}"]
  }

  statement {
    actions   = ["logs:GetLogEvents"]
    resources = ["arn:aws:logs:ap-northeast-2:${data.aws_caller_identity.current.account_id}:log-group:${module.ecs_host.api_log_group_names[each.key]}:log-stream:*"]
  }
}

resource "aws_iam_role" "ecs_deploy" {
  for_each = local.gha_envs

  name               = "lunote-deploy-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.ecs_deploy_assume.json
}

resource "aws_iam_role_policy" "ecs_deploy" {
  for_each = local.gha_envs

  name   = "deploy"
  role   = aws_iam_role.ecs_deploy[each.key].id
  policy = data.aws_iam_policy_document.ecs_deploy[each.key].json
}

resource "aws_lambda_function" "ecs_deploy" {
  for_each = local.gha_envs

  function_name = "lunote-deploy-${each.key}"
  role          = aws_iam_role.ecs_deploy[each.key].arn
  runtime       = "python3.13"
  architectures = ["arm64"]
  handler       = "ecs_deploy.handler"
  timeout       = 600 # 마이그레이션이 끝날 때까지 기다린다
  memory_size   = 256

  filename         = data.archive_file.ecs_deploy.output_path
  source_code_hash = data.archive_file.ecs_deploy.output_base64sha256

  environment {
    variables = {
      CLUSTER                      = module.ecs_host.cluster_name
      SERVICE                      = "api-${each.key}"
      API_BASE_TASK_DEFINITION     = module.ecs_host.api_task_definition_arns[each.key]
      MIGRATE_BASE_TASK_DEFINITION = module.ecs_host.migrate_task_definition_arns[each.key]
      ECR_REPOSITORY_NAME          = "lunote/api"
      ECR_REPOSITORY_URL           = module.ecr.repository_url
      LOG_GROUP                    = module.ecs_host.api_log_group_names[each.key]
    }
  }

  depends_on = [aws_cloudwatch_log_group.ecs_deploy]
}

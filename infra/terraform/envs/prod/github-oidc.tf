# GitHub Actions 배포 역할 — ARCHITECTURE §12 'EKS → ECS 전환'.
# 저장소에 AWS 키를 두지 않고 OIDC로 역할을 받는다. 저장소가 공개이므로 신뢰 조건이 유일한 울타리다:
#   staging 역할 = develop 브랜치에서 도는 워크플로만
#   prod 역할    = GitHub environment `prod`(승인 필수, develop만 배포 가능)를 쓰는 job만
# 포크의 PR은 sub가 `...:pull_request`라 어느 쪽도 받을 수 없다.

locals {
  gha_repo = "So1ky/LUNOTE"

  gha_envs = {
    staging = { sub = "repo:${local.gha_repo}:ref:refs/heads/develop", push_image = true }
    prod    = { sub = "repo:${local.gha_repo}:environment:prod", push_image = false }
  }

  ecs_arn_prefix = "arn:aws:ecs:ap-northeast-2:${data.aws_caller_identity.current.account_id}"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "gha_assume" {
  for_each = local.gha_envs

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value.sub]
    }
  }
}

data "aws_iam_policy_document" "gha_deploy" {
  for_each = local.gha_envs

  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # 배포 전에 이미지가 있는지 확인. push는 빌드를 하는 staging 역할만
  statement {
    sid = "EcrImage"
    actions = concat(
      ["ecr:DescribeImages", "ecr:BatchGetImage", "ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer"],
      each.value.push_image ? ["ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage"] : [],
    )
    resources = [module.ecr.repository_arn]
  }

  # 리소스 단위로 좁힐 수 없는 액션. 등록한 정의를 "실행"하려면 아래 PassRole·RunTask·UpdateService가 필요하다
  statement {
    sid       = "TaskDefinitions"
    actions   = ["ecs:RegisterTaskDefinition", "ecs:DescribeTaskDefinition", "ecs:ListTaskDefinitions"]
    resources = ["*"]
  }

  # 자기 환경의 역할만 태스크 정의에 넣을 수 있다 — staging 워크플로가 prod 역할(= prod 시크릿·버킷)을 쓰는 경로를 막는다
  statement {
    sid       = "PassOwnRoles"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.api[each.key].arn, module.ecs_host.execution_role_arns["api-${each.key}"]]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  statement {
    sid       = "RunMigration"
    actions   = ["ecs:RunTask"]
    resources = ["${local.ecs_arn_prefix}:task-definition/lunote-api-${each.key}-migrate:*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [module.ecs_host.cluster_arn]
    }
  }

  statement {
    sid       = "WatchTasks"
    actions   = ["ecs:DescribeTasks"]
    resources = ["${local.ecs_arn_prefix}:task/${module.ecs_host.cluster_name}/*"]
  }

  statement {
    sid       = "DeployService"
    actions   = ["ecs:UpdateService", "ecs:DescribeServices"]
    resources = ["${local.ecs_arn_prefix}:service/${module.ecs_host.cluster_name}/api-${each.key}"]
  }

  # 마이그레이션이 실패했을 때 그 로그를 워크플로에 출력
  statement {
    sid       = "ReadOwnLogs"
    actions   = ["logs:GetLogEvents"]
    resources = ["arn:aws:logs:ap-northeast-2:${data.aws_caller_identity.current.account_id}:log-group:${module.ecs_host.api_log_group_names[each.key]}:log-stream:*"]
  }
}

resource "aws_iam_role" "gha" {
  for_each = local.gha_envs

  name               = "lunote-gha-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.gha_assume[each.key].json
}

resource "aws_iam_role_policy" "gha_deploy" {
  for_each = local.gha_envs

  name   = "deploy"
  role   = aws_iam_role.gha[each.key].id
  policy = data.aws_iam_policy_document.gha_deploy[each.key].json
}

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

# CI는 태스크 정의를 등록하거나 태스크를 직접 띄울 수 없다 — 배포 Lambda(ecs-deploy.tf)에 "이 태그를 배포하라"고
# 요청만 한다. staging과 prod가 서버 한 대를 공유해서, 임의의 컨테이너 설정을 등록·실행할 수 있으면 서버 전체 권한이 된다.
data "aws_iam_policy_document" "gha_deploy" {
  for_each = local.gha_envs

  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # push는 빌드를 하는 staging 역할만
  statement {
    sid = "EcrImage"
    actions = concat(
      ["ecr:DescribeImages", "ecr:BatchGetImage", "ecr:BatchCheckLayerAvailability", "ecr:GetDownloadUrlForLayer"],
      each.value.push_image ? ["ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage"] : [],
    )
    resources = [module.ecr.repository_arn]
  }

  statement {
    sid       = "RequestDeploy"
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.ecs_deploy[each.key].arn]
  }

  # 배포 결과 확인(안정화 대기·롤백 감지). prod 역할은 "staging에서 지금 도는 이미지"를 확인하려고 staging 서비스도 읽는다
  statement {
    sid       = "WatchService"
    actions   = ["ecs:DescribeServices"]
    resources = [for env in(each.key == "prod" ? ["staging", "prod"] : [each.key]) : "${local.ecs_arn_prefix}:service/${module.ecs_host.cluster_name}/api-${env}"]
  }

  # 읽기 전용 — 리소스 단위로 좁힐 수 없는 액션
  statement {
    sid       = "ReadTaskDefinition"
    actions   = ["ecs:DescribeTaskDefinition"]
    resources = ["*"]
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

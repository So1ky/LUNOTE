data "aws_iam_policy_document" "tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:ecs:${local.region}:${local.account_id}:*"]
    }
  }
}

# --- 실행 역할: 이미지 pull·로그 쓰기·시크릿 주입 ---
# 시크릿을 읽는 주체가 실행 역할이므로 환경별로 나눈다(EKS에서 lunote-eso-{staging,prod}가 하던 분리와 같다).
# 이 분리는 "누가 어느 역할을 태스크 정의에 넣을 수 있는가"(iam:PassRole)로 완성된다 — 신뢰 정책만으로는
# staging 태스크 정의가 prod 역할을 지정하는 것을 막지 못한다. 배포 역할을 환경별로 나누고 PassRole을
# 자기 환경 역할로만 좁힌다(배포 파이프라인 단계).

locals {
  execution_secret_arns = merge(
    { for env, cfg in var.api : "api-${env}" => concat([cfg.app_secret_arn], cfg.extra_secret_arns) },
    { "admin-web" = [var.tailscale.secret_arn] },
    { "caddy" = [] },
  )
}

resource "aws_iam_role" "execution" {
  for_each = local.execution_secret_arns

  name               = "${var.name}-ecs-exec-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  for_each = local.execution_secret_arns

  role       = aws_iam_role.execution[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  for_each = { for k, arns in local.execution_secret_arns : k => arns if length(arns) > 0 }

  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = each.value
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  for_each = data.aws_iam_policy_document.execution_secrets

  name   = "secrets-read"
  role   = aws_iam_role.execution[each.key].id
  policy = each.value.json
}

# --- caddy 태스크 역할: DNS-01 검증 레코드만 ---

data "aws_iam_policy_document" "caddy_dns" {
  statement {
    actions   = ["route53:ChangeResourceRecordSets"]
    resources = ["arn:aws:route53:::hostedzone/${var.zone_id}"]

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsNormalizedRecordNames"
      values   = [for h in var.acme_hostnames : "_acme-challenge.${h}"]
    }

    condition {
      test     = "ForAllValues:StringEquals"
      variable = "route53:ChangeResourceRecordSetsRecordTypes"
      values   = ["TXT"]
    }
  }

  statement {
    actions   = ["route53:ListResourceRecordSets"]
    resources = ["arn:aws:route53:::hostedzone/${var.zone_id}"]
  }

  statement {
    actions   = ["route53:GetChange"]
    resources = ["arn:aws:route53:::change/*"]
  }

  statement {
    actions   = ["route53:ListHostedZonesByName", "route53:ListHostedZones"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "caddy" {
  name               = "${var.name}-caddy"
  assume_role_policy = data.aws_iam_policy_document.tasks_assume.json
}

resource "aws_iam_role_policy" "caddy_dns" {
  name   = "acme-dns01"
  role   = aws_iam_role.caddy.id
  policy = data.aws_iam_policy_document.caddy_dns.json
}

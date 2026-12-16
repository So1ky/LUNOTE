# ECS(EC2 방식) 호스트 한 대 — ARCHITECTURE §12 'EKS → ECS 전환'.
# 퍼블릭 서브넷 + Elastic IP. ALB·NAT 없이 호스트의 Caddy가 80·443을 받는다.

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  region     = data.aws_region.current.region
  account_id = data.aws_caller_identity.current.account_id
}

resource "aws_ecs_cluster" "this" {
  name = var.name

  # Container Insights는 지표 요금이 붙는다 — 알람은 로그 지표 필터로 만든다
  setting {
    name  = "containerInsights"
    value = "disabled"
  }
}

# --- 호스트 ---

data "aws_ssm_parameter" "ecs_ami" {
  name = "/aws/service/ecs/optimized-ami/amazon-linux-2023/arm64/recommended/image_id"
}

resource "aws_security_group" "host" {
  name        = "${var.name}-ecs-host"
  description = "ECS host: public 80/443 only (no SSH, access via SSM)"
  vpc_id      = var.vpc_id

  ingress {
    description = "HTTP (redirect to HTTPS)"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.name}-ecs-host" }
}

data "aws_iam_policy_document" "host_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

# 인스턴스 역할에는 ECS 에이전트와 SSM 권한만 둔다 — 앱 권한은 태스크 역할로 준다.
# IMDS hop limit 1이라 브리지 네트워크의 컨테이너는 이 역할을 받을 수 없다 — 그래서 모든 태스크를 bridge로 띄운다
# (host 네트워크 컨테이너는 IMDS에 닿아 이 역할로 같은 호스트의 다른 태스크 자격 증명까지 얻을 수 있다).
resource "aws_iam_role" "host" {
  name               = "${var.name}-ecs-host"
  assume_role_policy = data.aws_iam_policy_document.host_assume.json
}

resource "aws_iam_role_policy_attachment" "host_ecs" {
  role       = aws_iam_role.host.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_role_policy_attachment" "host_ssm" {
  role       = aws_iam_role.host.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "host" {
  name = "${var.name}-ecs-host"
  role = aws_iam_role.host.name
}

resource "aws_instance" "host" {
  ami                    = data.aws_ssm_parameter.ecs_ami.value
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [aws_security_group.host.id, var.app_security_group_id]
  iam_instance_profile   = aws_iam_instance_profile.host.name

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  user_data = templatefile("${path.module}/user_data.sh.tftpl", { cluster = aws_ecs_cluster.this.name })

  # 서비스 전체가 이 한 대에 있다. 새 AMI가 나오거나 user_data를 고쳤다고 plan이 조용히 교체·재시작하지 않게 한다
  # — 교체는 `-replace`로 의도적으로 한다(인증서·Tailscale 상태는 루트 디스크에 있어 새로 발급된다).
  lifecycle {
    ignore_changes = [ami, user_data]
  }

  tags = { Name = "${var.name}-ecs-host" }
}

# 정지 모드(ARCHITECTURE §12) — 인스턴스를 지우지 않고 멈춘다. 루트 디스크의 인증서·Tailscale 상태가 남아
# 다시 켜면 같은 이름·같은 주소로 돌아온다. 켜지면 ECS 에이전트가 다시 등록하고 서비스가 태스크를 띄운다.
resource "aws_ec2_instance_state" "host" {
  instance_id = aws_instance.host.id
  state       = var.stopped ? "stopped" : "running"
}

resource "aws_eip" "host" {
  domain = "vpc"
  tags   = { Name = "${var.name}-ecs-host" }

  # DNS가 이 주소를 직접 가리킨다 — 잃으면 이름이 남의 IP를 가리키게 된다
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_eip_association" "host" {
  instance_id   = aws_instance.host.id
  allocation_id = aws_eip.host.id
}

# --- 로그 ---

resource "aws_cloudwatch_log_group" "api" {
  for_each = var.api

  name              = "/${var.name}/ecs/api-${each.key}"
  retention_in_days = each.value.log_retention_days
}

resource "aws_cloudwatch_log_group" "caddy" {
  name              = "/${var.name}/ecs/caddy"
  retention_in_days = 30
}

resource "aws_cloudwatch_log_group" "admin_web" {
  name              = "/${var.name}/ecs/admin-web"
  retention_in_days = 30
}

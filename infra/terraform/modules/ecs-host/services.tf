# 태스크 정의 골격은 Terraform이 소유하고, 이미지 태그만 CI가 새 리비전으로 등록한다 —
# 그래서 서비스는 task_definition 변경을 무시한다.
#
# 배포는 "옛 태스크 중지 → 새 태스크 시작"(최소 0% / 최대 100%)이다. 호스트 포트가 고정이라
# 두 세대를 겹쳐 띄울 수 없다. 재시작 동안의 요청은 Caddy가 붙잡아 둔다(infra/caddy/Caddyfile).

locals {
  rds_ca_path = "/etc/rds-ca/rds-ca-ap-northeast-2.crt"

  log_options = { for k, group in merge(
    { for env, g in aws_cloudwatch_log_group.api : "api-${env}" => g.name },
    { caddy = aws_cloudwatch_log_group.caddy.name, "admin-web" = aws_cloudwatch_log_group.admin_web.name },
    ) : k => {
    logDriver = "awslogs"
    options = {
      "awslogs-group"         = group
      "awslogs-region"        = local.region
      "awslogs-stream-prefix" = "ecs"
      # CloudWatch가 느려져도 앱의 stdout 쓰기가 막히지 않게 한다. 대신 버퍼가 차면 로그를 버리므로 버퍼를 넉넉히 둔다
      # (API 로그 한 줄 ≈ 0.5KB → 3만 줄 분량). 결제 불일치는 로그 외에 Sentry·관리자 알림으로도 남는다.
      "mode"            = "non-blocking"
      "max-buffer-size" = "16m"
    }
  } }

  # k8s securityContext와 같은 조건: capability 전부 제거(여기) + 권한 상승 없음(no_new_privileges)
  # add = []를 명시한다 — ECS가 빈 배열로 돌려줘서, 빼면 plan마다 태스크 정의가 교체로 뜬다
  hardened = {
    capabilities = { add = [], drop = ["ALL"] }
  }
  no_new_privileges = ["no-new-privileges"]
}

# --- API (staging·prod) ---

resource "aws_ecs_task_definition" "api" {
  for_each = var.api

  family             = "${var.name}-api-${each.key}"
  network_mode       = "bridge"
  task_role_arn      = each.value.task_role_arn
  execution_role_arn = aws_iam_role.execution["api-${each.key}"].arn

  container_definitions = jsonencode(concat(
    [{
      name                   = "api"
      image                  = each.value.image
      essential              = true
      user                   = "1000:1000"
      dockerSecurityOptions  = local.no_new_privileges
      readonlyRootFilesystem = true
      memory                 = each.value.memory
      memoryReservation      = each.value.memory_reservation
      stopTimeout            = 45 # k8s terminationGracePeriodSeconds와 같다

      portMappings = [{ containerPort = 3000, hostPort = each.value.host_port, protocol = "tcp" }]

      linuxParameters = merge(local.hardened, {
        tmpfs = [{ containerPath = "/tmp", size = 64 }]
      })

      environment = [for k, v in merge(each.value.environment, {
        NODE_EXTRA_CA_CERTS = local.rds_ca_path
      }) : { name = k, value = v }]

      secrets = concat(
        [for key in each.value.secret_keys : { name = key, valueFrom = "${each.value.app_secret_arn}:${key}::" }],
        [for name, from in each.value.extra_secrets : { name = name, valueFrom = from }],
      )

      # 포트가 열렸는지만 본다(k8s liveness와 같다). /health는 DB가 죽으면 503이라, 그것으로 판정하면
      # DB 장애 때 태스크가 재시작을 반복한다.
      healthCheck = {
        command     = ["CMD", "node", "-e", "require('net').connect(3000,'127.0.0.1').on('connect',()=>process.exit(0)).on('error',()=>process.exit(1))"]
        interval    = 10
        timeout     = 5
        retries     = 3
        startPeriod = 60
      }

      links     = each.value.local_redis ? ["redis"] : []
      dependsOn = each.value.local_redis ? [{ containerName = "redis", condition = "HEALTHY" }] : []

      logConfiguration = local.log_options["api-${each.key}"]
    }],
    each.value.local_redis ? [{
      # staging 전용 비영속 Redis — k8s staging-redis.yaml과 같은 이미지·옵션
      name                   = "redis"
      image                  = "redis:7.4-alpine@sha256:858f009f9709ce576febc734aa78b8f6d624b82571f9ddb6bda4377c833b3499"
      essential              = true
      user                   = "999:999"
      dockerSecurityOptions  = local.no_new_privileges
      readonlyRootFilesystem = true
      memory                 = 96
      command                = ["--save", "", "--appendonly", "no", "--maxmemory", "64mb", "--maxmemory-policy", "noeviction"]

      linuxParameters = merge(local.hardened, {
        tmpfs = [{ containerPath = "/data", size = 16 }]
      })

      healthCheck = {
        command  = ["CMD", "redis-cli", "ping"]
        interval = 5
        timeout  = 3
        retries  = 3
      }

      logConfiguration = local.log_options["api-${each.key}"]
    }] : [],
  ))
}

# --- DB 마이그레이션 (배포 때 일회성으로 실행) ---
# API 태스크 정의를 그대로 쓰지 않는 이유: 호스트 포트가 고정이라, 서비스가 떠 있는 동안 같은 정의로
# 태스크를 하나 더 띄우면 포트 충돌로 배치되지 않는다. 포트와 Redis 없이 prisma만 실행한다
# (환경 변수는 k8s Job과 같다: DATABASE_URL, HOME). 이미지 태그는 API와 함께 CI가 새 리비전으로 바꾼다.
resource "aws_ecs_task_definition" "api_migrate" {
  for_each = var.api

  family             = "${var.name}-api-${each.key}-migrate"
  network_mode       = "bridge"
  execution_role_arn = aws_iam_role.execution["api-${each.key}"].arn

  container_definitions = jsonencode([{
    name                   = "migrate"
    image                  = each.value.image
    essential              = true
    user                   = "1000:1000"
    dockerSecurityOptions  = local.no_new_privileges
    readonlyRootFilesystem = true
    memory                 = 512
    memoryReservation      = 128
    command                = ["node_modules/.bin/prisma", "migrate", "deploy"]

    linuxParameters = merge(local.hardened, {
      tmpfs = [{ containerPath = "/tmp", size = 64 }]
    })

    environment = [{ name = "HOME", value = "/tmp" }]
    secrets     = [{ name = "DATABASE_URL", valueFrom = "${each.value.app_secret_arn}:DATABASE_URL::" }]

    logConfiguration = merge(local.log_options["api-${each.key}"], {
      options = merge(local.log_options["api-${each.key}"].options, { "awslogs-stream-prefix" = "migrate" })
    })
  }])
}

resource "aws_ecs_service" "api" {
  for_each = var.api

  name            = "api-${each.key}"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.api[each.key].arn
  desired_count   = each.value.desired_count
  launch_type     = "EC2"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  lifecycle {
    ignore_changes = [task_definition]
  }

  depends_on = [aws_instance.host]
}

# --- Caddy (80·443, TLS 종료) ---

resource "aws_ecs_task_definition" "caddy" {
  family             = "${var.name}-caddy"
  network_mode       = "bridge" # host로 띄우면 IMDS에 닿는다(main.tf 인스턴스 역할 주석)
  task_role_arn      = aws_iam_role.caddy.arn
  execution_role_arn = aws_iam_role.execution["caddy"].arn

  volume {
    name                = "caddy-data"
    host_path           = "/var/lib/caddy"
    configure_at_launch = false # 명시하지 않으면 plan마다 교체로 뜬다
  }

  container_definitions = jsonencode([{
    name                   = "caddy"
    image                  = var.images.caddy
    essential              = true
    readonlyRootFilesystem = true
    memory                 = 128
    memoryReservation      = 64

    portMappings = [
      { containerPort = 80, hostPort = 80, protocol = "tcp" },
      { containerPort = 443, hostPort = 443, protocol = "tcp" },
    ]

    environment = [{ name = "AWS_REGION", value = local.region }]

    mountPoints = [{ sourceVolume = "caddy-data", containerPath = "/data" }]

    linuxParameters = {
      capabilities = { drop = ["ALL"], add = ["NET_BIND_SERVICE"] }
      tmpfs        = [{ containerPath = "/config", size = 8 }]
    }

    logConfiguration = local.log_options["caddy"]
  }])
}

resource "aws_ecs_service" "caddy" {
  name            = "caddy"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.caddy.arn
  desired_count   = 1
  launch_type     = "EC2"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_instance.host]
}

# --- 관리자 웹 (정적 SPA + Tailscale, tailnet 전용) ---

locals {
  # Tailscale이 tailnet 인증서로 TLS를 끝내고 평문으로 관리자 웹 컨테이너에 넘긴다(EKS의 Tailscale Ingress와 같다).
  # $${TS_CERT_DOMAIN}은 Tailscale 컨테이너가 자기 ts.net 이름으로 바꾼다.
  tailscale_serve = jsonencode({
    TCP = { "443" = { HTTPS = true } }
    Web = { "$${TS_CERT_DOMAIN}:443" = { Handlers = { "/" = { Proxy = "http://admin-web:8080" } } } }
  })
}

resource "aws_ecs_task_definition" "admin_web" {
  family             = "${var.name}-admin-web"
  network_mode       = "bridge"
  execution_role_arn = aws_iam_role.execution["admin-web"].arn

  volume {
    name                = "tailscale-state"
    host_path           = "/var/lib/tailscale"
    configure_at_launch = false # 명시하지 않으면 plan마다 교체로 뜬다
  }

  container_definitions = jsonencode([
    {
      name                   = "admin-web"
      image                  = var.images.admin_web
      essential              = true
      user                   = "1000:1000"
      dockerSecurityOptions  = local.no_new_privileges
      readonlyRootFilesystem = true
      memory                 = 64

      linuxParameters = merge(local.hardened, {
        tmpfs = [{ containerPath = "/tmp", size = 16 }]
      })

      logConfiguration = local.log_options["admin-web"]
    },
    {
      name      = "tailscale"
      image     = "tailscale/tailscale:v1.106.5"
      essential = true
      memory    = 192
      links     = ["admin-web"]

      # ECS는 설정 파일을 마운트해 줄 수 없어, serve 설정을 환경 변수로 받아 파일로 쓴 뒤 원래 진입점을 실행한다
      entryPoint = ["/bin/sh", "-c", "printf '%s' \"$SERVE_JSON\" > /tmp/serve.json && exec /usr/local/bin/containerboot"]

      environment = [
        { name = "TS_HOSTNAME", value = var.tailscale.hostname },
        { name = "TS_EXTRA_ARGS", value = "--advertise-tags=${var.tailscale.tag}" },
        { name = "TS_STATE_DIR", value = "/var/lib/tailscale" },
        { name = "TS_USERSPACE", value = "true" }, # NET_ADMIN 없이 동작
        { name = "TS_SERVE_CONFIG", value = "/tmp/serve.json" },
        { name = "SERVE_JSON", value = local.tailscale_serve },
      ]

      secrets = [{ name = "TS_AUTHKEY", valueFrom = "${var.tailscale.secret_arn}:client_secret::" }]

      mountPoints = [{ sourceVolume = "tailscale-state", containerPath = "/var/lib/tailscale" }]

      logConfiguration = local.log_options["admin-web"]
    },
  ])
}

resource "aws_ecs_service" "admin_web" {
  name            = "admin-web"
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.admin_web.arn
  desired_count   = 1
  launch_type     = "EC2"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_instance.host]
}

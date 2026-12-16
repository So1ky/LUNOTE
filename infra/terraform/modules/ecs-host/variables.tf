variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_id" {
  description = "호스트를 둘 퍼블릭 서브넷"
  type        = string
}

variable "app_security_group_id" {
  description = "RDS·Redis 인그레스가 참조하는 SG(lunote-app) — 호스트에 함께 붙인다"
  type        = string
}

variable "instance_type" {
  type    = string
  default = "t4g.small"
}

variable "zone_id" {
  description = "Caddy가 DNS-01 검증 레코드를 쓰는 Route53 호스팅 영역"
  type        = string
}

variable "acme_hostnames" {
  description = "Caddy가 인증서를 받는 호스트 이름 — 이 이름의 _acme-challenge TXT 레코드만 바꿀 수 있다"
  type        = list(string)
}

variable "images" {
  description = "태스크 정의에 넣는 이미지(전체 URI, 태그 = git SHA)"
  type = object({
    caddy     = string
    admin_web = string
  })
}

variable "api" {
  description = "환경별 API 태스크 설정"
  type = map(object({
    image              = string # 처음 띄울 때의 이미지 — 이후 CI가 새 리비전으로 태그만 바꾼다
    host_port          = number
    desired_count      = number
    memory             = number # 하드 한도(MiB)
    memory_reservation = number
    log_retention_days = number
    task_role_arn      = string
    environment        = map(string)
    app_secret_arn     = string       # lunote/<env>/app
    secret_keys        = list(string) # 그 시크릿에서 환경 변수로 넣을 JSON 키
    extra_secrets      = map(string)  # 환경 변수 이름 => valueFrom (다른 시크릿의 키)
    extra_secret_arns  = list(string) # extra_secrets가 가리키는 시크릿 ARN (실행 역할 권한)
    local_redis        = bool         # true면 태스크 안에 비영속 Redis 컨테이너를 함께 띄운다(staging)
  }))
}

variable "tailscale" {
  description = "관리자 웹을 tailnet에 내는 Tailscale 컨테이너 설정"
  type = object({
    secret_arn = string # client_secret 키를 인증 키로 쓴다
    hostname   = string
    tag        = string
  })
}

variable "stopped" {
  description = "true면 호스트 인스턴스를 정지한다(정지 모드). 디스크·Elastic IP·서비스 정의는 남는다"
  type        = bool
  default     = false
}

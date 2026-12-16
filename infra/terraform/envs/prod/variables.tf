variable "enable_bastion" {
  description = "SSM 바스천 인스턴스 생성 — RDS/Redis 검증·운영 접속 시에만 true (기본 꺼짐, SG/IAM은 상시 유지)"
  type        = bool
  default     = false
}

variable "enable_nat_gateway" {
  description = "프라이빗 서브넷 아웃바운드 NAT — 프라이빗 서브넷에는 RDS·ElastiCache만 있어 기본은 끈다. 아웃바운드가 필요한 워크로드를 프라이빗 서브넷에 둘 때 true"
  type        = bool
  default     = false
}

variable "use_nat_instance" {
  description = "true면 fck-nat 인스턴스, false면 관리형 NAT Gateway. 아웃바운드 중단 손실이 NAT Gateway 요금(≈$42/월)을 넘으면 false로 되돌린다"
  type        = bool
  default     = true
}

variable "alert_email" {
  description = "CloudWatch 알람을 받을 이메일 — 공개 저장소라 기본값 없이 local.auto.tfvars(gitignore)로 준다. null이면 구독을 만들지 않는다"
  type        = string
  default     = null
}

variable "paused" {
  description = "정지 모드(ARCHITECTURE §12) — true면 RDS·ElastiCache를 지우고(RDS는 스냅샷을 남긴다) ECS 호스트를 정지한다. 서비스 전체가 내려간다"
  type        = bool
  default     = true
}

variable "rds_deletion_protection" {
  description = "RDS 삭제 보호 — 정지 모드로 내리기 직전에만 -var로 false를 준다(보호가 켜진 인스턴스는 지울 수 없다)"
  type        = bool
  default     = true
}

variable "rds_snapshot_name" {
  description = "내릴 때 남기는 RDS 최종 스냅샷 이름이자 올릴 때 복원하는 스냅샷. 다시 내릴 때는 새 이름으로 바꾼다(같은 이름으로는 못 만든다)"
  type        = string
  default     = "lunote-paused-20261216"
}

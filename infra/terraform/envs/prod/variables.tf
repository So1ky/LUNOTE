variable "enable_bastion" {
  description = "SSM 바스천 인스턴스 생성 — RDS/Redis 검증·운영 접속 시에만 true (기본 꺼짐, SG/IAM은 상시 유지)"
  type        = bool
  default     = false
}

variable "enable_nat_gateway" {
  description = "아웃바운드 NAT — 노드를 전부 내린 동안에만 false (scripts/infra-power.sh sleep). 노드가 있으면 반드시 true"
  type        = bool
  default     = true
}

variable "use_nat_instance" {
  description = "true면 fck-nat 인스턴스, false면 관리형 NAT Gateway. 아웃바운드 중단 손실이 NAT Gateway 요금(≈$42/월)을 넘으면 false로 되돌린다"
  type        = bool
  default     = true
}

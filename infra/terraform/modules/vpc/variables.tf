variable "name" {
  description = "VPC 이름 (리소스 접두어)"
  type        = string
  default     = "lunote"
}

variable "cluster_name" {
  description = "EKS 클러스터명 — Karpenter 서브넷 디스커버리 태그에 사용"
  type        = string
  default     = "lunote"
}

variable "enable_nat_gateway" {
  description = "프라이빗 서브넷 아웃바운드 NAT 활성화 — 노드 없는 구축 기간엔 false로 꺼서 비용 절약 (재생성 시 IP 변경됨)"
  type        = bool
  default     = true
}

variable "use_nat_instance" {
  description = "true면 fck-nat 인스턴스(t4g.nano), false면 관리형 NAT Gateway로 아웃바운드를 낸다"
  type        = bool
  default     = true
}

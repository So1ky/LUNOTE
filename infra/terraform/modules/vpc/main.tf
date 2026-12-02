locals {
  nat_instance_count = var.enable_nat_gateway && var.use_nat_instance ? 1 : 0
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = var.name
  cidr = "10.0.0.0/16"

  azs             = ["ap-northeast-2a", "ap-northeast-2c"]
  public_subnets  = ["10.0.0.0/20", "10.0.16.0/20"]
  private_subnets = ["10.0.128.0/20", "10.0.144.0/20"]

  # 비용: 아웃바운드는 기본적으로 아래 fck-nat 인스턴스가 맡는다 (ARCHITECTURE.md §4, 2026-12-02).
  # use_nat_instance=false면 관리형 NAT Gateway 1개(단일 AZ)로 되돌아간다.
  enable_nat_gateway = var.enable_nat_gateway && !var.use_nat_instance
  single_nat_gateway = true

  enable_dns_support   = true
  enable_dns_hostnames = true

  # EKS/Karpenter가 서브넷을 자동 발견하기 위한 태그 (Plan 3 선행 준비)
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    "karpenter.sh/discovery"          = var.cluster_name
  }
}

# NAT Gateway 시간 요금(≈$42/월) 대신 t4g.nano NAT 인스턴스(fck-nat AMI)를 쓴다.
# ASG(크기 1)가 죽은 인스턴스를 교체하고, 새 인스턴스는 부팅 때 고정 ENI와 EIP를 다시 붙이므로
# 라우팅 테이블 경로와 나가는 공인 IP는 교체 뒤에도 그대로다. 교체되는 몇 분은 아웃바운드가 끊긴다.
resource "aws_eip" "nat_instance" {
  count  = local.nat_instance_count
  domain = "vpc"

  tags = { Name = "${var.name}-nat-instance" }
}

module "fck_nat" {
  count   = local.nat_instance_count
  source  = "RaJiska/fck-nat/aws"
  version = "1.6.1"

  name      = "${var.name}-nat"
  vpc_id    = module.vpc.vpc_id
  subnet_id = module.vpc.public_subnets[0]

  instance_type      = "t4g.nano"
  ha_mode            = true
  eip_allocation_ids = [aws_eip.nat_instance[0].id]
}

# 기본 경로를 모듈에 맡기지 않고 여기서 만든다 — depends_on으로 인스턴스가 뜬 뒤에 경로가 바뀌게 하려는 것.
# single_nat_gateway라 프라이빗 라우팅 테이블은 1개다.
resource "aws_route" "nat_instance" {
  count = local.nat_instance_count

  route_table_id         = module.vpc.private_route_table_ids[0]
  destination_cidr_block = "0.0.0.0/0"
  network_interface_id   = module.fck_nat[0].eni_id

  depends_on = [module.fck_nat]
}

# 같은 리전 S3(Loki·Tempo, ECR 이미지 레이어)를 NAT 처리 요금($0.059/GB) 밖으로 — Gateway 엔드포인트는 무료.
# 프라이빗 라우팅 테이블에 S3 prefix list 경로가 추가된다. NAT를 지우는 수면 모드와 무관하게 유지된다.
data "aws_region" "current" {}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = { Name = "${var.name}-s3" }
}

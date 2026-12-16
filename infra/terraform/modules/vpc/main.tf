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

  # NAT는 기본으로 끈다(ARCHITECTURE.md §4) — 프라이빗 서브넷에는 RDS·ElastiCache만 있어 아웃바운드가 필요 없다.
  # 프라이빗 서브넷에 컴퓨트를 다시 둘 때 켠다: 아래 fck-nat 인스턴스, use_nat_instance=false면 관리형 NAT Gateway 1개.
  enable_nat_gateway = var.enable_nat_gateway && !var.use_nat_instance
  single_nat_gateway = true

  enable_dns_support   = true
  enable_dns_hostnames = true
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

# 같은 리전 S3(ECR 이미지 레이어 등)를 NAT 처리 요금($0.059/GB) 밖으로 — Gateway 엔드포인트는 무료.
# 프라이빗 라우팅 테이블에 S3 prefix list 경로가 추가된다. NAT를 꺼도 유지된다.
data "aws_region" "current" {}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = { Name = "${var.name}-s3" }
}

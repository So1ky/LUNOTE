output "vpc_id" {
  value = module.vpc.vpc_id
}

output "vpc_cidr" {
  value = module.vpc.vpc_cidr_block
}

output "public_subnet_ids" {
  value = module.vpc.public_subnets
}

output "private_subnet_ids" {
  value = module.vpc.private_subnets
}

output "private_subnet_ids_by_az" {
  description = "AZ 이름 → 프라이빗 서브넷 ID (특정 AZ에 고정해야 하는 리소스용)"
  value       = zipmap(module.vpc.azs, module.vpc.private_subnets)
}

output "nat_instance_public_ip" {
  description = "fck-nat 인스턴스의 고정 공인 IP (NAT Gateway 모드에서는 null)"
  value       = one(aws_eip.nat_instance[*].public_ip)
}

output "nat_instance_asg_name" {
  description = "fck-nat ASG 이름 — CloudWatch 알람 차원용 (NAT Gateway 모드에서는 null)"
  value       = one(module.fck_nat[*].name)
}

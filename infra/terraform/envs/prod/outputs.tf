output "vpc_id" {
  value = module.vpc.vpc_id
}

output "private_subnet_ids" {
  value = module.vpc.private_subnet_ids
}

output "public_subnet_ids" {
  value = module.vpc.public_subnet_ids
}

output "rds_endpoint" {
  value = one(module.rds[*].endpoint)
}

output "rds_master_secret_arn" {
  value = one(module.rds[*].master_user_secret_arn)
}

output "redis_endpoint" {
  value = one(module.redis[*].endpoint)
}

output "ecr_repository_url" {
  value = module.ecr.repository_url
}

output "attachment_buckets" {
  value = {
    staging = module.attachments_staging.bucket
    prod    = module.attachments_prod.bucket
  }
}

output "bastion_instance_id" {
  value = one(aws_instance.bastion[*].id)
}

output "api_role_arns" {
  value = { for env, role in aws_iam_role.api : env => role.arn }
}

output "ecs_cluster_name" {
  value = module.ecs_host.cluster_name
}

output "ecs_host_public_ip" {
  value = module.ecs_host.public_ip
}

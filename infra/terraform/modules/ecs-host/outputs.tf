output "cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "public_ip" {
  value = aws_eip.host.public_ip
}

output "instance_id" {
  value = aws_instance.host.id
}

output "api_log_group_names" {
  value = { for env, g in aws_cloudwatch_log_group.api : env => g.name }
}

output "cluster_arn" {
  value = aws_ecs_cluster.this.arn
}

output "execution_role_arns" {
  value = { for k, role in aws_iam_role.execution : k => role.arn }
}

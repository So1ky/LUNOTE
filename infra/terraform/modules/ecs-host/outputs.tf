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

output "caddy_log_group_name" {
  value = aws_cloudwatch_log_group.caddy.name
}

output "cluster_arn" {
  value = aws_ecs_cluster.this.arn
}

output "execution_role_arns" {
  value = { for k, role in aws_iam_role.execution : k => role.arn }
}

output "api_task_definition_arns" {
  description = "Terraform이 등록한 API 태스크 정의 리비전 — 배포 Lambda가 이 리비전을 원본으로 이미지 태그만 바꾼다"
  value       = { for env, td in aws_ecs_task_definition.api : env => td.arn }
}

output "migrate_task_definition_arns" {
  value = { for env, td in aws_ecs_task_definition.api_migrate : env => td.arn }
}

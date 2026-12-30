output "db_instance_id" {
  value = aws_db_instance.this.identifier
}

output "db_endpoint" {
  description = "Private endpoint; reachable only from inside the VPC."
  value       = aws_db_instance.this.address
}

output "db_master_secret_arn" {
  description = "Secrets Manager secret RDS created for the master password."
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "backup_check_function" {
  value = aws_lambda_function.backup_check.function_name
}

output "alerts_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

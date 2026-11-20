output "state_bucket" {
  description = "Name of the Terraform state bucket. Set it as the TF_STATE_BUCKET variable in GitHub."
  value       = aws_s3_bucket.state.id
}

output "plan_role_arn" {
  description = "Set as the AWS_PLAN_ROLE_ARN variable in GitHub."
  value       = aws_iam_role.plan.arn
}

output "apply_role_arn" {
  description = "Set as the AWS_APPLY_ROLE_ARN variable in GitHub."
  value       = aws_iam_role.apply.arn
}

output "oidc_subject_prefix" {
  description = "The sub claim prefix the CI roles trust."
  value       = local.oidc_subject_prefix
}

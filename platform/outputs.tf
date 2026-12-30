output "region" {
  value = var.region
}

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "private_subnet_ids" {
  value = module.vpc.private_subnets
}

output "public_subnet_ids" {
  value = module.vpc.public_subnets
}

output "cluster_name" {
  description = "Null when enable_eks is false, like the other cluster outputs."
  value       = one(module.eks[*].cluster_name)
}

output "cluster_endpoint" {
  value = one(module.eks[*].cluster_endpoint)
}

output "cluster_certificate_authority_data" {
  value = one(module.eks[*].cluster_certificate_authority_data)
}

output "user_data_bucket" {
  value = aws_s3_bucket.user_data.id
}

output "user_data_bucket_arn" {
  value = aws_s3_bucket.user_data.arn
}

output "jupyter_user_role_arn" {
  value = one(aws_iam_role.jupyter_user[*].arn)
}

output "jupyterhub_namespace" {
  value = var.jupyterhub_namespace
}

output "kms_key_arn" {
  value = aws_kms_key.platform.arn
}

output "ecr_repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "ecr_push_role_arn" {
  description = "Set as the AWS_ECR_PUSH_ROLE_ARN variable in GitHub."
  value       = aws_iam_role.ecr_push.arn
}

output "kubeconfig_command" {
  value = var.enable_eks ? "aws eks update-kubeconfig --region ${var.region} --name ${local.cluster_name}" : null
}

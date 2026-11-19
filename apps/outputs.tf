output "jupyterhub_url" {
  value = var.jupyterhub_url
}

output "port_forward_command" {
  value = "kubectl -n ${local.namespace} port-forward svc/proxy-public 8080:80"
}

output "user_s3_folders" {
  description = "Each user's private folder."
  value       = { for u in local.users : u => "s3://${local.bucket}/users/jupyter-${u}/" }
}

output "grafana_admin_password" {
  value     = var.enable_monitoring ? random_password.grafana[0].result : null
  sensitive = true
}

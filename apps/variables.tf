variable "name" {
  type    = string
  default = "ap"
}

variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "state_bucket" {
  description = "Terraform state bucket from the bootstrap stack (the Makefile reads it from ../backend.hcl)."
  type        = string
}

# ------------------------------------------------------------ JupyterHub ---

variable "jupyterhub_chart_version" {
  description = "Zero to JupyterHub Helm chart version (https://hub.jupyter.org/helm-chart/)."
  type        = string
  default     = "4.4.5"
}

variable "jupyter_users" {
  description = "GitHub usernames allowed to sign in. Each one gets a service account, a Pod Identity association and an S3 folder. Lower case."
  type        = list(string)

  validation {
    # GitHub usernames: letters, digits and single hyphens, up to 39 chars.
    # JupyterHub lower-cases names, and Kubernetes names must be lower case.
    condition     = alltrue([for u in var.jupyter_users : can(regex("^[a-z0-9]([a-z0-9-]{0,37}[a-z0-9])?$", u))])
    error_message = "Use lower-case GitHub usernames."
  }
}

variable "jupyter_admin_users" {
  description = "Subset of jupyter_users who are JupyterHub admins."
  type        = list(string)
  default     = []
}

variable "github_oauth_client_id" {
  description = "Client ID of the GitHub OAuth app used for sign-in."
  type        = string
}

variable "github_oauth_client_secret" {
  description = "Client secret of the GitHub OAuth app. Pass it as TF_VAR_github_oauth_client_secret; never commit it."
  type        = string
  sensitive   = true
}

variable "jupyterhub_url" {
  description = "Base URL users open. The default works with `make hub` (kubectl port-forward), so nothing is exposed to the internet. The GitHub OAuth app callback must be <this>/hub/oauth_callback."
  type        = string
  default     = "http://localhost:8080"
}

variable "proxy_service_type" {
  description = "ClusterIP (default, reach it with port-forward) or LoadBalancer (public Classic/NLB; only with TLS in front - see README)."
  type        = string
  default     = "ClusterIP"

  validation {
    condition     = contains(["ClusterIP", "LoadBalancer"], var.proxy_service_type)
    error_message = "Use ClusterIP or LoadBalancer."
  }
}

variable "singleuser_image" {
  description = "Notebook image. Default is the upstream Jupyter scipy image; set it to the ECR notebook image once CI has pushed one."
  type = object({
    name = string
    tag  = string
  })
  default = {
    name = "quay.io/jupyter/scipy-notebook"
    tag  = "2026-11-16"
  }
}

variable "cull_idle_timeout_seconds" {
  description = "Stop a user's server after this long with no activity."
  type        = number
  default     = 1800
}

variable "cull_max_age_seconds" {
  description = "Stop any server after this long, even if active (0 = never)."
  type        = number
  default     = 28800
}

# ------------------------------------------------------------ monitoring ---

variable "enable_monitoring" {
  description = "Phase 5: install kube-prometheus-stack with JupyterHub alerts."
  type        = bool
  default     = false
}

variable "kube_prometheus_stack_chart_version" {
  type    = string
  default = "93.4.1"
}

variable "alert_slack_webhook_url" {
  description = "Optional Slack incoming webhook for Alertmanager. Empty = alerts only show in the Alertmanager UI."
  type        = string
  default     = ""
  sensitive   = true
}

variable "name" {
  description = "Short name used as a prefix for every resource."
  type        = string
  default     = "ap"
}

variable "region" {
  description = "AWS region. eu-west-2 is London."
  type        = string
  default     = "eu-west-2"
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the CI roles, as owner/name."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repo))
    error_message = "Use the form owner/name."
  }
}

variable "github_apply_environment" {
  description = "GitHub Actions environment that is allowed to assume the apply role. Add required reviewers to it in GitHub."
  type        = string
  default     = "production"
}

variable "budget_limit_usd" {
  description = "Monthly cost budget in USD. Alerts fire at 50%, 80% and 100% actual, and 100% forecast."
  type        = number
  default     = 40
}

variable "budget_alert_emails" {
  description = "Email addresses that receive budget alerts."
  type        = list(string)

  validation {
    condition     = length(var.budget_alert_emails) > 0
    error_message = "Give at least one email address for budget alerts."
  }
}

variable "create_github_oidc_provider" {
  description = "Set false if the account already has the token.actions.githubusercontent.com OIDC provider."
  type        = bool
  default     = true
}

variable "github_oidc_subject_prefix" {
  description = <<-EOT
    Start of the GitHub OIDC `sub` claim the CI roles trust. Leave null for the
    classic format, repo:<owner>/<name>. Repositories using GitHub's immutable
    subject send repo:<owner>@<owner-id>/<name>@<repo-id> instead, which still
    matches if the repo is renamed and does NOT match a re-created repo with the
    same name. Find yours with:
      gh api repos/<owner>/<name>/actions/oidc/customization/sub --jq .sub_claim_prefix
  EOT
  type        = string
  default     = null
}

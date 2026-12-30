variable "name" {
  description = "Short name used as a prefix for every resource. Must match the bootstrap stack."
  type        = string
  default     = "ap"
}

variable "region" {
  type    = string
  default = "eu-west-2"
}

variable "github_repo" {
  description = "GitHub repository (owner/name) whose main branch may push images to ECR."
  type        = string
}

# ---------------------------------------------------------------- network ---

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "single_nat_gateway" {
  description = "One NAT gateway for all AZs. Cheaper (about $33/month less per AZ), but one AZ failure cuts egress for all."
  type        = bool
  default     = true
}

# -------------------------------------------------------------------- eks ---

variable "enable_eks" {
  description = "Set false to leave out the EKS cluster and the JupyterHub user role. The dashboard and database stacks do not need them; the apps stack does."
  type        = bool
  default     = true
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version. Check `aws eks describe-cluster-versions` for what is in standard support."
  type        = string
  default     = "1.35"
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "CIDRs allowed to reach the public EKS API. Narrow this to your IP. GitHub-hosted runners need access if CI applies the apps stack."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

variable "cluster_admin_arns" {
  description = "IAM user or role ARNs that get cluster-admin through EKS access entries: put the identity you run terraform with here. For an SSO role, drop the path: arn:aws:iam::<acct>:role/AWSReservedSSO_<name>. The GitHub apply role is added automatically."
  type        = list(string)
  default     = []
}

variable "node_instance_types" {
  type    = list(string)
  default = ["t3.large"]
}

variable "node_capacity_type" {
  description = "ON_DEMAND or SPOT. SPOT is about 60-70% cheaper but nodes can be reclaimed, which kills running notebooks."
  type        = string
  default     = "ON_DEMAND"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.node_capacity_type)
    error_message = "Use ON_DEMAND or SPOT."
  }
}

variable "node_min_size" {
  type    = number
  default = 1
}

variable "node_desired_size" {
  type    = number
  default = 2
}

variable "node_max_size" {
  type    = number
  default = 3
}

variable "jupyterhub_namespace" {
  description = "Namespace the apps stack installs JupyterHub into. The user role only works for pods in this namespace."
  type        = string
  default     = "jupyterhub"
}

# --------------------------------------------------------------- security ---

variable "enable_cloudtrail" {
  type    = bool
  default = true
}

variable "cloudtrail_object_lock_mode" {
  description = "GOVERNANCE lets an admin delete logs early with s3:BypassGovernanceRetention, which keeps `terraform destroy` clean. Use COMPLIANCE in production: then nobody, including root, can delete logs until retention ends."
  type        = string
  default     = "GOVERNANCE"

  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.cloudtrail_object_lock_mode)
    error_message = "Use GOVERNANCE or COMPLIANCE."
  }
}

variable "cloudtrail_retention_days" {
  type    = number
  default = 1
}

variable "enable_guardduty" {
  description = "Set false if the account already has a GuardDuty detector in this region (only one is allowed)."
  type        = bool
  default     = true
}

variable "manage_account_public_access_block" {
  description = "Turn on the account-wide S3 public access block. Destroy removes it again, so set false if your account already manages it elsewhere."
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

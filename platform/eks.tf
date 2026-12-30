# The GitHub apply role from the bootstrap stack. Looked up by name so the two
# stacks do not share state.
data "aws_iam_role" "github_apply" {
  name = "${var.name}-gha-apply"
}

locals {
  # Explicit admin list instead of enable_cluster_creator_admin_permissions.
  # The "creator" entry is computed from whoever runs the plan, so a laptop
  # apply followed by a CI apply would swap the entry and lock one side out.
  cluster_admins = toset(concat([data.aws_iam_role.github_apply.arn], var.cluster_admin_arns))
}

module "eks" {
  count   = var.enable_eks ? 1 : 0
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = local.cluster_name
  kubernetes_version = var.kubernetes_version

  # STANDARD: EKS upgrades the cluster when standard support ends instead of
  # moving it to extended support, which costs 6x more per hour.
  upgrade_policy = {
    support_type = "STANDARD"
  }
  deletion_protection = false

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.cluster_endpoint_public_access_cidrs
  endpoint_private_access      = true

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = false
  access_entries = {
    for arn in local.cluster_admins : replace(arn, "/[^a-zA-Z0-9]/", "-") => {
      principal_arn = arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:${local.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  enabled_log_types                      = ["api", "audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = 7

  # IRSA's OIDC provider is not needed: all workload identity here uses EKS
  # Pod Identity. See README "IRSA vs Pod Identity".
  enable_irsa = false

  addons = {
    vpc-cni = {
      before_compute = true
    }
    eks-pod-identity-agent = {
      before_compute = true
    }
    kube-proxy = {}
    coredns    = {}
    aws-ebs-csi-driver = {
      pod_identity_association = [{
        role_arn        = module.ebs_csi_pod_identity[0].iam_role_arn
        service_account = "ebs-csi-controller-sa"
      }]
    }
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = var.node_instance_types
      capacity_type  = var.node_capacity_type

      min_size     = var.node_min_size
      max_size     = var.node_max_size
      desired_size = var.node_desired_size

      # disk_size is ignored when the module builds a launch template (the
      # default), so the root volume is set here instead. Notebook images
      # are 2-3 GB each, and the 20 GiB default fills up quickly.
      block_device_mappings = {
        root = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 50
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }

      # Hop limit 1: containers cannot reach the node's instance metadata
      # service, so a notebook cannot borrow the node role's credentials.
      # (JupyterHub also blocks 169.254.169.254 with iptables; this is the
      # second layer.)
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }

      labels = {
        "workload" = "general"
      }
    }
  }
}

module "ebs_csi_pod_identity" {
  count   = var.enable_eks ? 1 : 0
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 2.0"

  name                      = "${var.name}-ebs-csi"
  attach_aws_ebs_csi_policy = true
}

# Phase 2 + 3: JupyterHub from the Zero to JupyterHub chart, GitHub sign-in,
# one pod per user, idle culler, and per-user AWS identity via Pod Identity.

locals {
  namespace = local.platform.jupyterhub_namespace
  users     = toset(var.jupyter_users)
  bucket    = local.platform.user_data_bucket

  # Runs inside the hub. Called before every spawn: point the pod at that
  # user's own service account (which has its own Pod Identity association)
  # and tell the notebook where its S3 folder is.
  per_user_hook = <<-PY
    def per_user_identity(spawner):
        name = spawner.user.name  # already lower-cased by JupyterHub
        spawner.service_account = f"jupyter-{name}"
        # Copy, do not mutate: the config dict is shared by all spawners.
        spawner.environment = {
            **spawner.environment,
            "USER_S3_BUCKET": "${local.bucket}",
            "USER_S3_PREFIX": f"s3://${local.bucket}/users/jupyter-{name}/",
            "SHARED_DATASETS": "s3://${local.bucket}/datasets/",
        }

    c.KubeSpawner.pre_spawn_hook = per_user_identity
    # The user's Kubernetes API token is not needed (it has no RBAC anyway).
    # Pod Identity uses its own projected token, so AWS access still works.
    c.KubeSpawner.automount_service_account_token = False
  PY

  jupyterhub_values = {
    proxy = {
      service = {
        type = var.proxy_service_type
      }
      chp = {
        resources = {
          requests = { cpu = "50m", memory = "128Mi" }
          limits   = { memory = "256Mi" }
        }
      }
    }

    hub = {
      config = {
        JupyterHub = {
          authenticator_class = "github"
          # Lets Prometheus scrape /hub/metrics without a token. Only
          # reachable inside the cluster.
          authenticate_prometheus = !var.enable_monitoring
        }
        GitHubOAuthenticator = {
          client_id          = var.github_oauth_client_id
          client_secret      = var.github_oauth_client_secret
          oauth_callback_url = "${var.jupyterhub_url}/hub/oauth_callback"
          allowed_users      = var.jupyter_users
          scope              = ["read:user"]
        }
        Authenticator = {
          admin_users = var.jupyter_admin_users
        }
      }
      extraConfig = {
        "10-per-user-identity" = local.per_user_hook
      }
      resources = {
        requests = { cpu = "100m", memory = "256Mi" }
        limits   = { memory = "1Gi" }
      }
      networkPolicy = {
        ingress = var.enable_monitoring ? [{
          from = [{
            namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "monitoring" } }
          }]
          ports = [{ port = 8081 }]
        }] : []
      }
    }

    singleuser = {
      image = {
        name = var.singleuser_image.name
        tag  = var.singleuser_image.tag
      }
      defaultUrl   = "/lab"
      startTimeout = 600 # first pull of a 2-3 GB image on a new node is slow

      cpu = {
        guarantee = 0.25
        limit     = 1
      }
      memory = {
        guarantee = "1G"
        limit     = "2G"
      }

      storage = {
        type     = "dynamic"
        capacity = "5Gi"
        dynamic = {
          storageClass = kubernetes_storage_class_v1.gp3.metadata[0].name
        }
      }

      # Layer 1 of 2 against borrowing the node role (layer 2 is the IMDS hop
      # limit of 1 on the node group). Pod Identity uses 169.254.170.23, a
      # different address, so it is not affected.
      cloudMetadata = {
        blockWithIptables = true
      }

      networkPolicy = {
        egress = [{
          to    = [{ ipBlock = { cidr = "169.254.170.23/32" } }]
          ports = [{ port = 80, protocol = "TCP" }]
        }]
      }
    }

    # Idle culler: stops servers nobody is using, which is what lets the
    # cluster scale back down.
    cull = {
      enabled = true
      timeout = var.cull_idle_timeout_seconds
      every   = 300
      maxAge  = var.cull_max_age_seconds
      users   = false
    }

    # Faster, more predictable applies on a small cluster. The cost is a slow
    # first spawn on each new node while the image downloads.
    prePuller = {
      hook       = { enabled = false }
      continuous = { enabled = false }
    }
    scheduling = {
      userScheduler = { enabled = false }
    }
  }
}

resource "kubernetes_namespace_v1" "jupyterhub" {
  metadata {
    name = local.namespace
    labels = {
      # Warn/audit only: the chart's metadata-blocking init container needs
      # NET_ADMIN, which "baseline" enforcement would reject.
      "pod-security.kubernetes.io/warn"  = "baseline"
      "pod-security.kubernetes.io/audit" = "baseline"
    }
  }
}

# EKS clusters from 1.30 have no default StorageClass. The hub database and
# every user's home directory need one.
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "true"
    }
  }
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Delete" # volume goes when the PVC goes: clean destroy
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type      = "gp3"
    encrypted = "true"
  }
}

# --------------------------------------------- per-user identity (phase 3) ---

resource "kubernetes_service_account_v1" "user" {
  for_each = local.users

  metadata {
    name      = "jupyter-${each.key}"
    namespace = kubernetes_namespace_v1.jupyterhub.metadata[0].name
    labels = {
      "app.kubernetes.io/part-of" = "jupyterhub"
      "analytical-platform/user"  = each.key
    }
  }
  automount_service_account_token = false
}

resource "aws_eks_pod_identity_association" "user" {
  for_each = local.users

  cluster_name    = local.platform.cluster_name
  namespace       = local.namespace
  service_account = kubernetes_service_account_v1.user[each.key].metadata[0].name
  role_arn        = local.platform.jupyter_user_role_arn
}

resource "helm_release" "jupyterhub" {
  name       = "jupyterhub"
  repository = "https://hub.jupyter.org/helm-chart/"
  chart      = "jupyterhub"
  version    = var.jupyterhub_chart_version
  namespace  = kubernetes_namespace_v1.jupyterhub.metadata[0].name

  values = [yamlencode(local.jupyterhub_values)]

  timeout = 900
  wait    = true

  # Associations must exist before any user pod is created, or the Pod
  # Identity webhook does not inject credentials into it.
  depends_on = [aws_eks_pod_identity_association.user]
}

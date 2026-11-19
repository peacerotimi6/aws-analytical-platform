# Phase 5: kube-prometheus-stack (Prometheus, Alertmanager, Grafana,
# node-exporter, kube-state-metrics) plus alerts for the platform.
# Reach Grafana with `make grafana`; the admin password is in the
# grafana_admin_password output.

resource "random_password" "grafana" {
  count   = var.enable_monitoring ? 1 : 0
  length  = 24
  special = false
}

locals {
  slack_enabled = var.alert_slack_webhook_url != ""

  alertmanager_config = {
    route = {
      receiver        = local.slack_enabled ? "slack" : "null"
      group_by        = ["alertname", "namespace"]
      group_wait      = "30s"
      group_interval  = "5m"
      repeat_interval = "4h"
      routes = [{
        receiver = "null"
        matchers = ["alertname = \"Watchdog\""]
      }]
    }
    receivers = concat(
      [{ name = "null" }],
      local.slack_enabled ? [{
        name = "slack"
        slack_configs = [{
          api_url       = var.alert_slack_webhook_url
          channel       = "#platform-alerts"
          send_resolved = true
          title         = "{{ .CommonLabels.alertname }} ({{ .Status }})"
          text          = "{{ range .Alerts }}{{ .Annotations.summary }}\n{{ end }}"
        }]
      }] : []
    )
  }

  platform_alerts = {
    groups = [
      {
        name = "jupyterhub"
        rules = [
          {
            alert  = "JupyterHubDown"
            expr   = "up{job=\"jupyterhub\"} == 0"
            for    = "5m"
            labels = { severity = "critical" }
            annotations = {
              summary = "JupyterHub hub is not answering /hub/metrics. Nobody can sign in or start a server."
            }
          },
          {
            alert  = "JupyterSpawnFailures"
            expr   = "increase(jupyterhub_server_spawn_duration_seconds_count{status=\"failure\"}[15m]) > 0"
            labels = { severity = "warning" }
            annotations = {
              summary = "One or more notebook servers failed to start in the last 15 minutes."
            }
          },
          {
            alert  = "JupyterUserPodPending"
            expr   = "sum by (pod) (kube_pod_status_phase{namespace=\"${local.namespace}\", pod=~\"jupyter-.*\", phase=\"Pending\"}) > 0"
            for    = "10m"
            labels = { severity = "warning" }
            annotations = {
              summary = "User pod {{ $labels.pod }} has been Pending for 10 minutes: probably no node capacity. Check the node group max size."
            }
          },
          {
            alert  = "JupyterHomeVolumeAlmostFull"
            expr   = "kubelet_volume_stats_available_bytes{namespace=\"${local.namespace}\"} / kubelet_volume_stats_capacity_bytes{namespace=\"${local.namespace}\"} < 0.10"
            for    = "15m"
            labels = { severity = "warning" }
            annotations = {
              summary = "Home volume {{ $labels.persistentvolumeclaim }} is over 90% full."
            }
          },
        ]
      },
      {
        name = "nodes"
        rules = [
          {
            alert  = "NodeMemoryPressureHigh"
            expr   = "(1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) > 0.85"
            for    = "10m"
            labels = { severity = "warning" }
            annotations = {
              summary = "Node {{ $labels.instance }} memory use over 85% for 10 minutes. User kernels may be OOM-killed."
            }
          },
        ]
      },
    ]
  }

  kps_values = {
    # EKS runs these on the managed control plane; they cannot be scraped,
    # and leaving them on gives permanent false "...Down" alerts.
    kubeControllerManager = { enabled = false }
    kubeScheduler         = { enabled = false }
    kubeEtcd              = { enabled = false }
    kubeProxy             = { enabled = false }

    prometheus = {
      prometheusSpec = {
        retention = "2d"
        # No persistent volume: metrics are lost on restart, but there is
        # nothing to clean up on destroy and no EBS cost. Production: add
        # storageSpec, or remote-write to Amazon Managed Prometheus.
        resources = {
          requests = { cpu = "100m", memory = "512Mi" }
          limits   = { memory = "1536Mi" }
        }
        additionalScrapeConfigs = [{
          job_name     = "jupyterhub"
          metrics_path = "/hub/metrics"
          static_configs = [{
            targets = ["hub.${local.namespace}.svc:8081"]
          }]
        }]
      }
    }

    alertmanager = {
      config = local.alertmanager_config
    }

    additionalPrometheusRulesMap = {
      analytical-platform = local.platform_alerts
    }

    grafana = {
      adminPassword = var.enable_monitoring ? random_password.grafana[0].result : ""
      persistence   = { enabled = false }
    }
  }
}

resource "kubernetes_namespace_v1" "monitoring" {
  count = var.enable_monitoring ? 1 : 0
  metadata {
    name = "monitoring"
  }
}

resource "helm_release" "kube_prometheus_stack" {
  count = var.enable_monitoring ? 1 : 0

  name       = "kps"
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.kube_prometheus_stack_chart_version
  namespace  = kubernetes_namespace_v1.monitoring[0].metadata[0].name

  values  = [yamlencode(local.kps_values)]
  timeout = 900
}

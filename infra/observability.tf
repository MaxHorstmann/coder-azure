# OpenTelemetry Collector: receives OTLP traces from coderd and scrapes coderd's
# Prometheus /metrics. For now everything goes to the `debug` exporter (the
# collector's own logs); swap it for a real backend exporter later.
#
#   kubectl -n observability logs deploy/otel-collector -f

resource "kubernetes_namespace_v1" "observability" {
  metadata {
    name = "observability"
  }

  depends_on = [azurerm_role_assignment.aks_cluster_admin]
}

locals {
  otel_collector_name = "otel-collector"
  # In-cluster OTLP/gRPC endpoint, used by coderd (see coder.tf).
  otel_collector_otlp_grpc = "http://${local.otel_collector_name}.${kubernetes_namespace_v1.observability.metadata[0].name}.svc.cluster.local:4317"
}

resource "helm_release" "otel_collector" {
  name       = local.otel_collector_name
  namespace  = kubernetes_namespace_v1.observability.metadata[0].name
  repository = "https://open-telemetry.github.io/opentelemetry-helm-charts"
  chart      = "opentelemetry-collector"
  version    = var.otel_collector_chart_version

  values = [yamlencode({
    fullnameOverride = local.otel_collector_name
    mode             = "deployment"
    replicaCount     = 1

    # contrib build: includes the prometheus receiver and most exporters.
    image = { repository = "otel/opentelemetry-collector-contrib" }

    # Single small node: keep requests tiny. memory_limiter (chart default)
    # caps usage at 80% of the limit.
    resources = {
      requests = { cpu = "50m", memory = "128Mi" }
      limits   = { memory = "256Mi" }
    }

    # Pod discovery for the prometheus receiver below.
    clusterRole = {
      create = true
      rules = [{
        apiGroups = [""]
        resources = ["pods"]
        verbs     = ["get", "list", "watch"]
      }]
    }

    # Only OTLP is used; drop the chart's default Jaeger/Zipkin listeners.
    ports = {
      jaeger-compact = { enabled = false }
      jaeger-thrift  = { enabled = false }
      jaeger-grpc    = { enabled = false }
      zipkin         = { enabled = false }
    }

    config = {
      receivers = {
        jaeger = null
        zipkin = null
        prometheus = {
          config = {
            scrape_configs = [{
              job_name        = "coderd"
              scrape_interval = "30s"
              kubernetes_sd_configs = [{
                role       = "pod"
                namespaces = { names = [kubernetes_namespace_v1.coder.metadata[0].name] }
              }]
              relabel_configs = [
                # coderd's chart names its metrics port "prometheus-http" (:2112).
                {
                  source_labels = ["__meta_kubernetes_pod_container_port_name"]
                  regex         = "prometheus-http"
                  action        = "keep"
                },
                {
                  source_labels = ["__meta_kubernetes_pod_name"]
                  target_label  = "pod"
                },
              ]
            }]
          }
        }
      }

      exporters = {
        # "basic" logs one summary line per batch; use "detailed" to dump
        # every span/data point.
        debug = { verbosity = "basic" }
      }

      service = {
        pipelines = {
          traces = {
            receivers  = ["otlp"]
            processors = ["memory_limiter", "batch"]
            exporters  = ["debug"]
          }
          metrics = {
            receivers  = ["otlp", "prometheus"]
            processors = ["memory_limiter", "batch"]
            exporters  = ["debug"]
          }
          logs = {
            receivers  = ["otlp"]
            processors = ["memory_limiter", "batch"]
            exporters  = ["debug"]
          }
        }
      }
    }
  })]
}

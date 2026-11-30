# Kubernetes resources Coder needs before its Helm chart is installed.
# See https://coder.com/docs/install/server/kubernetes/

resource "kubernetes_namespace_v1" "coder" {
  metadata {
    name = "coder"
  }

  # Cluster-admin for the identity running Terraform must exist before any
  # Kubernetes API call.
  depends_on = [azurerm_role_assignment.aks_cluster_admin]
}

# Database URL for coderd, referenced from the Helm values as
# CODER_PG_CONNECTION_URL -> secretKeyRef { name: coder-db-url, key: url }.
resource "kubernetes_secret_v1" "coder_db_url" {
  metadata {
    name      = "coder-db-url"
    namespace = kubernetes_namespace_v1.coder.metadata[0].name
  }

  data = {
    url = format(
      "postgres://%s:%s@%s:5432/%s?sslmode=require",
      azurerm_postgresql_flexible_server.main.administrator_login,
      random_password.postgres_admin.result,
      azurerm_postgresql_flexible_server.main.fqdn,
      azurerm_postgresql_flexible_server_database.coder.name,
    )
  }
}

# --- Coder (step 4 of the install guide) ----------------------------------------

locals {
  coder_access_url = "https://${var.coder_domain}"
}

resource "helm_release" "coder" {
  name       = "coder"
  namespace  = kubernetes_namespace_v1.coder.metadata[0].name
  repository = "https://helm.coder.com/v2"
  chart      = "coder"
  version    = var.coder_chart_version

  # Waits for the pod to be ready (includes DB migrations on first start).
  wait    = true
  timeout = 600

  values = [yamlencode({
    coder = {
      env = [
        {
          name = "CODER_PG_CONNECTION_URL"
          valueFrom = {
            secretKeyRef = {
              name = kubernetes_secret_v1.coder_db_url.metadata[0].name
              key  = "url"
            }
          }
        },
        { name = "CODER_ACCESS_URL", value = local.coder_access_url },
        { name = "CODER_WILDCARD_ACCESS_URL", value = "*.${var.coder_domain}" },
        { name = "CODER_OAUTH2_GITHUB_DEFAULT_PROVIDER_ENABLE", value = "false" },
        # Prometheus metrics on container port 2112 ("prometheus-http"). Not on
        # the Service or ingress; view ad hoc with:
        #   kubectl -n coder port-forward deploy/coder 2112
        { name = "CODER_PROMETHEUS_ENABLE", value = "true" },
        # Export traces over OTLP/gRPC to the in-cluster collector
        # (observability.tf).
        { name = "CODER_TRACE_ENABLE", value = "true" },
        { name = "OTEL_EXPORTER_OTLP_ENDPOINT", value = local.otel_collector_otlp_grpc },
      ]

      # Traefik is the only public entry point; coderd serves plain HTTP inside
      # the cluster.
      service = { type = "ClusterIP" }

      ingress = {
        enable       = true
        className    = "traefik"
        host         = var.coder_domain
        wildcardHost = "*.${var.coder_domain}"
        tls = {
          enable             = true
          secretName         = "coder-tls"
          wildcardSecretName = "coder-tls"
        }
      }

      # coderd idles at ~5m CPU and ~550Mi RSS. Keep the CPU request small: with
      # a single node (max=1), a rolling update needs room for a second coderd
      # pod. Keep the memory request above actual RSS so coderd isn't an early
      # eviction candidate under node memory pressure.
      resources = {
        requests = { cpu = "100m", memory = "768Mi" }
        limits   = { memory = "2Gi" }
      }
    }
  })]

  depends_on = [helm_release.traefik, helm_release.coder_tls]
}

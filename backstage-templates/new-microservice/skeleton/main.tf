# skeleton/main.tf

terraform {
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.31"
    }
  }
}

provider "kubernetes" {
  config_path    = "~/.kube/config"
  config_context = "kind-platform-dev"
}

resource "kubernetes_namespace" "tenant" {
  metadata {
    name = "${{ values.tenantName }}"
    labels = {
      "platform.io/managed-by" = "argocd"
      "platform.io/tenant"     = "${{ values.tenantName }}"
    }
  }
}

resource "kubernetes_service_account" "app_sa" {
  metadata {
    name      = "app-service-account"
    namespace = kubernetes_namespace.tenant.metadata[0].name
  }
}

resource "kubernetes_role" "app_role" {
  metadata {
    name      = "app-limited-access"
    namespace = kubernetes_namespace.tenant.metadata[0].name
  }

  rule {
    api_groups = [""]
    resources  = [
      {%- for resource in values.allowedResources %}
      "${{ resource }}",
      {%- endfor %}
    ]
    verbs = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding" "app_binding" {
  metadata {
    name      = "app-role-binding"
    namespace = kubernetes_namespace.tenant.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.app_role.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.app_sa.metadata[0].name
    namespace = kubernetes_namespace.tenant.metadata[0].name
  }
}

resource "kubernetes_resource_quota" "tenant_quota" {
  metadata {
    name      = "${{ values.tenantName }}-quota"
    namespace = kubernetes_namespace.tenant.metadata[0].name
  }

  spec {
    hard = {
      "requests.cpu"    = "${{ values.requestsCpu }}"
      "requests.memory" = "${{ values.requestsMemory }}"
      "limits.cpu"      = "${{ values.limitsCpu }}"
      "limits.memory"   = "${{ values.limitsMemory }}"
      "pods"            = "${{ values.maxPods }}"
    }
  }
}

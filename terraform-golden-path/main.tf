# ~/platform-project/terraform-golden-path/main.tf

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

resource "kubernetes_namespace" "team_alpha" {
  metadata {
    name = "team-alpha"
    labels = {
      "platform.io/managed-by" = "terraform"
      "platform.io/tenant"     = "team-alpha"
    }
  }
}

resource "kubernetes_service_account" "app_sa" {
  metadata {
    name      = "app-service-account"
    namespace = kubernetes_namespace.team_alpha.metadata[0].name
  }
}

resource "kubernetes_role" "app_role" {
  metadata {
    name      = "app-limited-access"
    namespace = kubernetes_namespace.team_alpha.metadata[0].name
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "configmaps"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding" "app_binding" {
  metadata {
    name      = "app-role-binding"
    namespace = kubernetes_namespace.team_alpha.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.app_role.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.app_sa.metadata[0].name
    namespace = kubernetes_namespace.team_alpha.metadata[0].name
  }
}

resource "kubernetes_resource_quota" "team_alpha_quota" {
  metadata {
    name      = "team-alpha-quota"
    namespace = kubernetes_namespace.team_alpha.metadata[0].name
  }

  spec {
    hard = {
      "requests.cpu"    = "1"
      "requests.memory" = "1Gi"
      "limits.cpu"      = "2"
      "limits.memory"   = "2Gi"
      "pods"            = "10"
    }
  }
}

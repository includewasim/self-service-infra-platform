#!/usr/bin/env bash
# Bring up the whole platform:
#   kind cluster (or an existing cluster) -> ArgoCD -> monitoring stack + Argo Rollouts -> tenant ApplicationSet.
# Safe to re-run: every step skips work that is already done.
#
# Usage:
#   scripts/cluster-up.sh
#   PLATFORM_REVISION=my-branch scripts/cluster-up.sh   # point ArgoCD at a branch instead of main
#   KUBE_CONTEXT=platform-eks scripts/cluster-up.sh      # use an existing cluster (EKS) instead of kind
set -euo pipefail

CLUSTER_NAME="platform-dev"
CONTEXT="${KUBE_CONTEXT:-kind-${CLUSTER_NAME}}"
ARGOCD_VERSION="v3.6.7"
REVISION="${PLATFORM_REVISION:-main}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '\n==> %s\n' "$*"; }

required=(kubectl)
[[ -z "${KUBE_CONTEXT:-}" ]] && required+=(docker kind)
for tool in "${required[@]}"; do
  command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }
done

if [[ -n "${KUBE_CONTEXT:-}" ]]; then
  log "existing cluster (context '${CONTEXT}')"
  kubectl --context "${CONTEXT}" get nodes
else
  log "kind cluster '${CLUSTER_NAME}'"
  if grep -qx "${CLUSTER_NAME}" <<<"$(kind get clusters)"; then
    echo "already exists"
  else
    kind create cluster --config "${REPO_ROOT}/cluster/kind-config.yaml" --wait 120s
  fi
fi
kubectl config use-context "${CONTEXT}" >/dev/null

log "ArgoCD ${ARGOCD_VERSION}"
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
# --server-side: the ApplicationSet CRD is too large for client-side apply (see docs/decisions.md #3).
kubectl apply -n argocd --server-side --force-conflicts \
  -f "https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml" >/dev/null
kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=300s
kubectl -n argocd rollout status deploy/argocd-applicationset-controller --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s

log "Grafana admin credentials (generated here, never stored in Git)"
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
if kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1; then
  echo "secret grafana-admin already exists"
else
  password="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)"
  kubectl -n monitoring create secret generic grafana-admin \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="${password}" >/dev/null
  echo "created secret grafana-admin"
fi

log "Platform Applications (tracking revision: ${REVISION})"
for app in monitoring.yaml argo-rollouts.yaml tenant-appset.yaml; do
  sed -E "s|^([[:space:]]*(targetRevision\|revision):)[[:space:]]*main[[:space:]]*$|\1 ${REVISION}|" \
    "${REPO_ROOT}/argocd-apps/${app}" | kubectl apply -f -
done

cat <<EOF

Done. Monitoring syncs automatically; tenants wait for a human sync (merge = review gate).

  Sync a tenant:      scripts/argocd-sync.sh tenant-demo-api
  Grafana:            kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3001:80
                      user: admin   password: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
  Prometheus:         kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
  ArgoCD UI:          kubectl -n argocd port-forward svc/argocd-server 8080:443
  Tear down:          kind delete cluster --name ${CLUSTER_NAME}   (EKS: scripts/eks-down.sh)
EOF

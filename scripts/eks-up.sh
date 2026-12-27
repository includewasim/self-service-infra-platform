#!/usr/bin/env bash
# Create the EKS cluster with Terraform, then install the same platform as on kind:
#   terraform apply -> kubeconfig -> scripts/cluster-up.sh (ArgoCD, monitoring, tenants).
# Costs money while it runs (about $0.20/hour, see docs/decisions.md #19). Tear down with scripts/eks-down.sh.
#
# Usage:
#   AWS_ACCOUNT_ID=123456789012 scripts/eks-up.sh
#   AWS_ACCOUNT_ID=... AWS_PROFILE=other-profile PLATFORM_REVISION=my-branch scripts/eks-up.sh
set -euo pipefail

: "${AWS_ACCOUNT_ID:?set AWS_ACCOUNT_ID to the 12-digit account this cluster belongs in}"
PROFILE="${AWS_PROFILE:-platform-lab}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${REPO_ROOT}/infra/aws-eks"

log() { printf '\n==> %s\n' "$*"; }

for tool in aws terraform kubectl curl; do
  command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }
done

log "AWS identity (profile '${PROFILE}')"
actual="$(aws sts get-caller-identity --profile "${PROFILE}" --query Account --output text | tr -d '\r')"
if [[ "${actual}" != "${AWS_ACCOUNT_ID}" ]]; then
  echo "profile '${PROFILE}' is account ${actual}, expected ${AWS_ACCOUNT_ID}: refusing to continue" >&2
  exit 1
fi
echo "account ${actual}"

# Only this machine's current public IP may reach the Kubernetes API.
my_ip="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
tf_vars=(-var "aws_account_id=${AWS_ACCOUNT_ID}" -var "aws_profile=${PROFILE}" -var "admin_cidrs=[\"${my_ip}/32\"]")

log "terraform apply (VPC, IAM roles, EKS control plane, node group: about 15 minutes)"
terraform -chdir="${TF_DIR}" init -input=false >/dev/null
terraform -chdir="${TF_DIR}" apply -input=false -auto-approve "${tf_vars[@]}"

log "kubeconfig"
eval "$(terraform -chdir="${TF_DIR}" output -raw kubeconfig_command)"
kubectl --context platform-eks wait --for=condition=Ready nodes --all --timeout=300s

KUBE_CONTEXT=platform-eks "${REPO_ROOT}/scripts/cluster-up.sh"

cat <<EOF

EKS is up and billing by the hour. When you are done:
  scripts/eks-down.sh      (AWS_ACCOUNT_ID must be set the same way)
EOF

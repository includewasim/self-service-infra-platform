#!/usr/bin/env bash
# Destroy the EKS cluster and everything Terraform created, then check that nothing billable
# is left in the region. Exits non-zero if it finds anything.
#
# Usage:
#   AWS_ACCOUNT_ID=123456789012 scripts/eks-down.sh
set -euo pipefail

: "${AWS_ACCOUNT_ID:?set AWS_ACCOUNT_ID to the 12-digit account the cluster is in}"
PROFILE="${AWS_PROFILE:-platform-lab}"
REGION="${AWS_REGION:-ap-south-1}"
CLUSTER="platform-eks"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${REPO_ROOT}/infra/aws-eks"

log() { printf '\n==> %s\n' "$*"; }
aws_() { aws --profile "${PROFILE}" --region "${REGION}" --output text "$@"; }

actual="$(aws sts get-caller-identity --profile "${PROFILE}" --query Account --output text | tr -d '\r')"
[[ "${actual}" == "${AWS_ACCOUNT_ID}" ]] || { echo "profile '${PROFILE}' is account ${actual}, expected ${AWS_ACCOUNT_ID}" >&2; exit 1; }

# The platform creates no LoadBalancer Services or PersistentVolumes, but if someone added one
# by hand, its ELB or EBS volume would block the VPC delete and keep billing. Remove them first.
if grep -qx "${CLUSTER}" <<<"$(kubectl config get-contexts -o name)"; then
  log "removing any LoadBalancer Services and PVCs created outside Terraform"
  kubectl --context "${CLUSTER}" get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' \
    | while read -r ns name; do [[ -n "${ns}" ]] && kubectl --context "${CLUSTER}" -n "${ns}" delete svc "${name}"; done || true
  kubectl --context "${CLUSTER}" delete pvc -A --all --wait=true || true
fi

log "terraform destroy (about 10 minutes)"
terraform -chdir="${TF_DIR}" init -input=false >/dev/null
terraform -chdir="${TF_DIR}" destroy -input=false -auto-approve \
  -var "aws_account_id=${AWS_ACCOUNT_ID}" -var "aws_profile=${PROFILE}" -var 'admin_cidrs=["127.0.0.1/32"]'

kubectl config delete-context "${CLUSTER}" >/dev/null 2>&1 || true

log "checking ${REGION} for anything left that bills"
left=0
check() {
  local what="$1" out="$2"
  if [[ -n "${out//[[:space:]]/}" && "${out}" != "None" ]]; then
    echo "LEFT: ${what}: ${out}"
    left=1
  else
    echo "none: ${what}"
  fi
}
check "EKS clusters" "$(aws_ eks list-clusters --query 'clusters')"
check "EC2 instances (not terminated)" "$(aws_ ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId')"
check "EBS volumes" "$(aws_ ec2 describe-volumes --query 'Volumes[].VolumeId')"
check "load balancers" "$(aws_ elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerName')"
check "classic load balancers" "$(aws_ elb describe-load-balancers --query 'LoadBalancerDescriptions[].LoadBalancerName')"
check "NAT gateways" "$(aws_ ec2 describe-nat-gateways --filter Name=state,Values=pending,available --query 'NatGateways[].NatGatewayId')"
check "Elastic IPs" "$(aws_ ec2 describe-addresses --query 'Addresses[].PublicIp')"
check "VPCs from this stack" "$(aws_ ec2 describe-vpcs --filters Name=tag:Project,Values=self-service-infra-platform --query 'Vpcs[].VpcId')"

if [[ "${left}" -ne 0 ]]; then
  echo "Something is still running in ${REGION}: delete it or it keeps billing." >&2
  exit 1
fi
echo "Clean: nothing billable left in ${REGION}."

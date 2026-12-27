#!/usr/bin/env bash
# Trigger a one-off ArgoCD sync for an Application and wait until it is Synced and Healthy.
# This is the deliberate human step for tenants (their ApplicationSet has no auto-sync).
# Uses kubectl only, so the argocd CLI is not required.
#
# Usage: scripts/argocd-sync.sh tenant-demo-api [timeout-seconds]
set -euo pipefail

app="${1:?usage: $0 <application-name> [timeout-seconds]}"
timeout="${2:-300}"

kubectl -n argocd get application "${app}" >/dev/null
kubectl -n argocd patch application "${app}" --type merge \
  -p '{"operation":{"initiatedBy":{"username":"argocd-sync.sh"},"sync":{"syncStrategy":{"hook":{}}}}}' >/dev/null
echo "sync requested for ${app}"

deadline=$((SECONDS + timeout))
while (( SECONDS < deadline )); do
  sync="$(kubectl -n argocd get application "${app}" -o jsonpath='{.status.sync.status}')"
  health="$(kubectl -n argocd get application "${app}" -o jsonpath='{.status.health.status}')"
  phase="$(kubectl -n argocd get application "${app}" -o jsonpath='{.status.operationState.phase}')"
  echo "  sync=${sync:-?} health=${health:-?} operation=${phase:-?}"
  if [[ "${phase}" == "Failed" || "${phase}" == "Error" ]]; then
    kubectl -n argocd get application "${app}" -o jsonpath='{.status.operationState.message}'; echo
    exit 1
  fi
  if [[ "${sync}" == "Synced" && "${health}" == "Healthy" && "${phase}" == "Succeeded" ]]; then
    echo "${app} is Synced and Healthy"
    exit 0
  fi
  sleep 5
done
echo "timed out after ${timeout}s waiting for ${app}" >&2
exit 1

#!/usr/bin/env bash
# Unit-test the SLO alert rules with promtool.
# PrometheusRule objects wrap the rule groups in Kubernetes metadata, so the groups are
# extracted with yq first. Uses local promtool/yq when installed, otherwise their Docker images.
set -euo pipefail

PROMETHEUS_VERSION="v3.17.0"   # keep in step with the Prometheus the chart runs
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"
mkdir -p slo/tests/.generated

run_yq() {
  if command -v yq >/dev/null; then yq "$@"
  else MSYS_NO_PATHCONV=1 docker run --rm -i mikefarah/yq:4 "$@"; fi
}

run_promtool() {
  if command -v promtool >/dev/null; then promtool "$@"
  else
    # pwd -W gives a Windows path under Git Bash; plain pwd elsewhere.
    MSYS_NO_PATHCONV=1 docker run --rm -v "$(pwd -W 2>/dev/null || pwd):/work" -w /work \
      --entrypoint promtool "quay.io/prometheus/prometheus:${PROMETHEUS_VERSION}" "$@"
  fi
}

run_yq '.spec' < gitops-manifests/demo-api/slo-rules.yaml > slo/tests/.generated/demo-api-rules.yaml
run_promtool check rules slo/tests/.generated/demo-api-rules.yaml
run_promtool test rules slo/tests/demo-api.test.yaml

#!/usr/bin/env bash
# Run a command up to N times, 15 s apart. For CI steps that download from the network:
# kubeconform fetches schemas from raw.githubusercontent.com, which sometimes refuses
# GitHub's own runners. A real validation error fails all attempts and still fails the job.
#
# Usage: scripts/retry.sh 3 kubeconform -strict ...
set -euo pipefail

attempts="${1:?usage: $0 <attempts> <command> [args...]}"
shift
for ((i = 1; i <= attempts; i++)); do
  "$@" && exit 0
  echo "attempt ${i}/${attempts} failed" >&2
  if ((i < attempts)); then sleep 15; fi
done
exit 1

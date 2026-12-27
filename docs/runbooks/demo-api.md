# Runbook: demo-api

For the SLOs and the thinking behind the alerts, see [docs/slo/demo-api.md](../slo/demo-api.md). This page is what to *do*.

**Rule one: roll back first, investigate after.** If the burn started near a deploy, revert the deploy before working out why it broke. Every change to this service is a Git commit, so a revert is always available and always safe.

---

## DemoApiErrorBudgetBurnFast (page)

The error budget will be gone within days at the current rate. Users are seeing errors or slow responses now.

### 1. Confirm and size it (2 minutes)

Open Grafana → **demo-api / SLOs** (`kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3001:80`).

- **Burn rate, short windows:** which SLO is burning, `availability` or `latency`?
- **Requests per second by status:** a 5xx band means errors; latency percentiles climbing means slowness.
- **Deploys:** the dashed annotations mark every ArgoCD sync of `tenant-demo-api`. A deploy just before the burn started is the first suspect.

Or from the terminal:

```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090 &
curl -sG localhost:9090/api/v1/query --data-urlencode 'query=slo:sli_error:ratio_rate5m{service="demo-api"}'
```

### 2. Find the last change (1 minute)

First, did a canary release just abort? demo-api releases as a canary (decision #18): a new version gets 20% of traffic and is rolled back automatically if its error rate is too high.

```bash
kubectl -n demo-api get rollout demo-api        # Degraded + RolloutAborted = a canary was stopped
kubectl -n demo-api get analysisrun --sort-by=.metadata.creationTimestamp | tail -3
```

If it aborted, users are already back on the previous version: skip to step 3 only to revert the commit, so Git matches what is running and ArgoCD stops showing Degraded.

```bash
kubectl -n argocd get application tenant-demo-api \
  -o jsonpath='{range .status.history[*]}{.deployedAt}{"  "}{.revision}{"\n"}{end}'
git log --oneline -5 -- gitops-manifests/demo-api/
```

The newest `deployedAt` is the last deploy. If it's within a few minutes of when the burn started, go to step 3. If nothing was deployed recently, go to step 4.

### 3. Roll back (5 minutes)

```bash
git revert --no-edit <bad-commit>      # creates a new commit; history is kept
git push
# open and merge the PR (the merge is the review step), then deliver it:
scripts/argocd-sync.sh tenant-demo-api
```

Then watch **Burn rate, short windows** fall. The 5-minute error ratio should be back near 0 within about 5 minutes of the sync. The page can keep firing for up to 30 more minutes if it came through the 6h+30m pair (see the SLO doc), so judge recovery by the 5-minute ratio, not by the alert clearing.

### 4. No recent deploy: look at the pods

```bash
kubectl -n demo-api get pods                          # restarts? not Ready?
kubectl -n demo-api describe pods | grep -A5 'Last State'   # OOMKilled? probe failures?
kubectl -n demo-api logs -l app.kubernetes.io/name=demo-api --since=15m --tail=50
kubectl -n demo-api get events --sort-by=.lastTimestamp | tail -20
```

- **OOMKilled:** raise the memory limit in `gitops-manifests/demo-api/rollout.yaml` (PR, merge, sync).
- **Node trouble:** `kubectl get nodes`; pods stuck `Pending` mean the quota or the node is full (`kubectl -n demo-api describe resourcequota`).

### 5. After it's over

- Note the time the burn started, when the alert fired, when the rollback was synced and when the 5-minute ratio returned to 0.
- Budget spent: `slo:error_budget_remaining:ratio{service="demo-api"}` before and after.
- If the incident spent more than 20% of the budget, write a postmortem in [`docs/incidents/`](../incidents/) (error budget policy).

---

## DemoApiErrorBudgetBurnSlow (ticket)

Nothing urgent, but the SLO will be missed this window if the trend continues. Work it during the day.

1. Same dashboard. Look at **Burn rate, long windows** to see whether it's a steady leak or the tail of an earlier incident. After an incident the 3d window stays high for days even though nothing is wrong now.
2. If the 1h and 5m burn rates are already back near 0, it's the tail of a fixed incident: confirm the postmortem exists, then leave it.
3. If it's an ongoing leak, find which requests fail: `sum by (path, status) (rate(http_request_duration_seconds_count{namespace="demo-api", status=~"5.."}[1h]))`.

---

## DemoApiNoTraffic (ticket)

The SLO alerts can't see anything while no requests reach the service.

```bash
kubectl -n demo-api get pods -l app.kubernetes.io/name=traffic-generator
kubectl -n demo-api logs deploy/traffic-generator --tail=20
kubectl -n demo-api get endpoints demo-api      # empty = no Ready pods behind the Service
```

If the endpoints are empty, every pod is failing readiness, which is a real outage: treat it as a page and start from step 4 above.

---

## DemoApiClientErrorSpike (ticket)

More than 5% of requests are getting a 4xx for 10 minutes. 4xx is outside the SLO, because it usually means the caller sent something wrong. A jump right after a deploy usually means the new version is wrong instead.

1. Which codes and paths: `sum by (status, path) (rate(http_request_duration_seconds_count{namespace="demo-api", status=~"4.."}[10m]))`.
2. Did it start at a deploy? Check the **Deploys** markers on the dashboard, or step 2 of the page runbook above. If so, revert it.
3. A steady trickle of `404`s on unknown paths is client noise, not a bug.

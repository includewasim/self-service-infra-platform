# demo-api: service level objectives

| | |
|---|---|
| Service | `demo-api` (podinfo, 2 replicas) in namespace `demo-api` |
| Owner | platform team (this repo) |
| Rules | [`gitops-manifests/demo-api/slo-rules.yaml`](../../gitops-manifests/demo-api/slo-rules.yaml) |
| Tests | [`slo/tests/demo-api.test.yaml`](../../slo/tests/demo-api.test.yaml), run by `scripts/test-slo-rules.sh` and CI |
| Dashboard | Grafana → **demo-api / SLOs** ([`slo-dashboard.yaml`](../../gitops-manifests/demo-api/slo-dashboard.yaml)) |

## SLOs

Measured over a rolling **28-day** window.

| SLO | SLI (good events / valid events) | Target | Error budget |
|---|---|---|---|
| Availability | requests that did not return 5xx / all requests | 99.5% | 0.5% of requests, about 3.4 hours of full outage in 28 days |
| Latency | requests served in under 250 ms / all requests | 99% | 1% of requests may be slower |

**Valid events** are HTTP requests to the service, minus the kubelet's `/healthz` and `/readyz` probes. Probes aren't user traffic: a failing readiness probe takes a pod out of the Service, and counting it as a user-facing error would double-count the same failure. A unit test checks that failing probes don't move the SLI.

**Why these numbers:** the service answers in about 5 ms at p95 on a laptop, so 250 ms leaves a lot of room. That's deliberate. An SLO describes what users need, not what the system happens to do today. Setting it at current performance would page on noise. 99.5% availability is a reasonable starting point for an internal service that has redundancy (two replicas) but no on-call rotation behind it.

## Alerts

Burn rate = how fast the error budget is being spent. At a burn rate of 1 the budget lasts exactly 28 days.

| Alert | Severity | Fires when | Budget spent before it fires |
|---|---|---|---|
| `DemoApiErrorBudgetBurnFast` | page | burn rate > 14.4 over 1h **and** 5m, or > 6 over 6h **and** 30m | 2% (1h rule) or 5% (6h rule) |
| `DemoApiErrorBudgetBurnSlow` | ticket | burn rate > 3 over 1d **and** 2h, or > 1 over 3d **and** 6h | 10% (1d rule) or 10% (3d rule) |
| `DemoApiNoTraffic` | ticket | no valid requests for 10 minutes | n/a: the SLO alerts can't see anything without traffic |
| `DemoApiClientErrorSpike` | ticket | more than 5% of requests get a 4xx, for 10 minutes | n/a: outside the SLO; catches server bugs that answer with 4xx (2026-12-27 drill) |

Each pair has a **long window**, which shows the budget is really being spent, and a **short window**, which shows it is still happening. This is the multiwindow, multi-burn-rate method from chapter 5 of Google's *SRE Workbook*. The short window also sets how long an alert keeps firing after the fix: up to 5 minutes for the 1h+5m pair, up to 30 minutes for the 6h+30m pair, and up to 6 hours for the slow ticket pair. Without it, the 1h rule alone would keep paging for up to an hour after recovery.

**Seen on the live cluster:** about 25–50% of requests were sent to `/status/500` for 6 minutes. The 5-minute error ratio reached 50%, the page went pending, then fired at 15:37:33, about 6 minutes after the errors began. It came through the 6h+30m pair, because Prometheus had only been up a few minutes, so the 1h window was still mostly healthy traffic. Alertmanager showed it active. The 5-minute ratio was back to 0 five minutes after the errors stopped, and the page kept firing until the errors left the 30-minute window, as designed.

Every rule is covered by a unit test, and each test was checked against a deliberately broken copy of the rules:

| Broken rule | Test that catches it |
|---|---|
| 1h page threshold raised from 14.4x to 50x | short sharp outage pages through the 1h window |
| 6h page threshold raised from 6x to 20x | sustained 5% errors page through the 6h window |
| probe requests counted in the SLI | healthy traffic fires nothing |

## When an alert fires

The full step-by-step is in the [runbook](../runbooks/demo-api.md). In short:

1. Open **demo-api / SLOs** in Grafana. The *Burn rate* panels show which SLO and which window is hot. *Requests per second by status* and *Latency percentiles* show whether it's errors or slowness.
2. Check what changed. In this platform every change is a Git commit, so the first question is the ArgoCD history: `kubectl -n argocd get application tenant-demo-api -o jsonpath='{.status.history}'`.
3. If a recent change lines up with the start of the burn, roll it back: `git revert` the commit, merge, and sync the tenant (`scripts/argocd-sync.sh tenant-demo-api`). Roll back first, investigate after.
4. If nothing changed, look at the pods: `kubectl -n demo-api get pods`, `kubectl -n demo-api logs -l app.kubernetes.io/name=demo-api`, and `kubectl -n demo-api describe pods` for OOM kills, restarts and failing probes.
5. `DemoApiNoTraffic`: check that `traffic-generator` is running and that the Service has endpoints (`kubectl -n demo-api get endpoints demo-api`).

A worked example: the [2026-12-27 incident drill postmortem](../incidents/2026-12-27-demo-api-bad-release.md).

## Error budget policy

- **Budget left (above 0):** normal work. Ship changes as usual.
- **Budget spent (0 or below):** changes to `demo-api` are limited to reliability fixes and rollbacks until the 28-day availability is back above target.
- **One incident spends more than 20% of the budget:** it gets a written postmortem with at least one action item.

## Limits of this setup

- Prometheus on kind keeps data in the pod's `emptyDir`, so a Prometheus restart resets the 28-day window. The `Budget left` panel only reflects data since the last restart. A real cluster would use persistent storage, or long-term storage such as Thanos or Mimir.
- Alertmanager has no receivers configured, so alerts show in the Alertmanager and Prometheus UIs but notify no one. Wiring up a receiver (Slack, PagerDuty) is a one-line change per route once there is somewhere to send them.

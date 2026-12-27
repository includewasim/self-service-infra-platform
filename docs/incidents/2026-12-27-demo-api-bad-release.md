# Postmortem: demo-api bad release (incident drill)

| | |
|---|---|
| Date | 2026-12-27 (times IST) |
| Type | **Planned game day.** The bad release was shipped on purpose to test detection, the runbook and rollback. Everything below was measured, not estimated. |
| Severity | Page (`DemoApiErrorBudgetBurnFast`) |
| Duration | 7 min of user-facing errors (16:17:04 deploy → 16:23:57 rollback rolled out) |
| Time to detect | 5 min 30 s (deploy → page firing) |
| Time to mitigate | 1 min 23 s (page firing → rollback rolled out) |
| Status | Resolved. All 4 action items done; the drill was re-run against the fix (see the end). |

Blameless: this is about how the system and the process behaved, not about who pushed the commit.

## Summary

A change to `demo-api` turned on podinfo's random-error mode, which makes roughly a third of requests fail. It went out through the normal GitOps path: commit, push, ArgoCD sync. The SLO page fired 5½ minutes later. Following the [runbook](../runbooks/demo-api.md), the on-call engineer matched the start of the burn to the last ArgoCD deploy, reverted the commit and synced the revert. Errors stopped within seconds of the rollout. The 5-minute error ratio was back to 0 at 16:29:34.

## Impact

- **Requests affected:** between 16:10 and 16:26, demo-api served 3,066 successful requests and about 494 failed ones: 155 × `500`, 175 × `409`, 164 × `400`. That's **about 14% of requests failing** while the bad release was live.
- **What the SLO saw:** only the 155 `500`s. The availability SLI counts 5xx and treats 4xx as client mistakes, so it saw about a third of the real failures (see "What went badly").
- **Error budget:** at the measured ~4.4 requests/s, 28 days is about 10.6 million requests, and the 0.5% budget is about 53,000 failed requests. The 155 counted errors used **about 0.3% of the 28-day budget**; all 494 failures would be about 0.9%. The dashboard showed the budget as heavily overspent, because Prometheus had only ~30 minutes of history after a restart before the drill. That's a known limit of the lab setup ([SLO doc](../slo/demo-api.md#limits-of-this-setup)), and it also kept the slow-burn ticket pending after the page had cleared.

## Timeline

| Time | Event |
|---|---|
| 16:11:21 | Prometheus restarted to give the drill a clean baseline; healthy traffic only |
| 16:16:27 | Commit `cb99f4e` ("ship a bad release", adds `--random-error=true`) pushed |
| 16:17:04 | ArgoCD syncs `tenant-demo-api` to `cb99f4e`: **deploy, errors start** |
| 16:17:05 | Both pods rolled out on the bad version |
| 16:20:34 | `DemoApiErrorBudgetBurnFast` pending (5m error ratio 6.9%) |
| 16:22:34 | **Page fires** (5m error ratio 10.7%, 1h 4.7%) |
| 16:22:53 | Runbook step 1: confirmed it's the availability SLO burning |
| 16:22:58 | Runbook step 2: ArgoCD history shows the deploy of `cb99f4e` at 16:17, matching the start of the burn: decision to roll back |
| 16:23:29 | Revert commit `ae73975` pushed. The first `git revert` failed on a wrong flag, costing about 20 s |
| 16:23:54 | ArgoCD syncs the revert |
| 16:23:57 | Both pods on the reverted version: **mitigated, errors stop** |
| 16:29:34 | 5-minute error ratio back to 0 |
| 16:34:30 | Page resolves, once the errors left the 30-minute window |

## Root cause

A configuration change enabled a failure mode in the service (`--random-error=true`) and was delivered straight to the running cluster. In a real team, the equivalent is a buggy release or a debug flag left on. Nothing between the merge and the sync checks whether the new version behaves. The tenant sync is a deliberate human step, but it reviews *that* a change ships, not *how it behaves* once it does.

## What went well

- **The alert worked as designed.** It paged 5½ minutes after the deploy, through the 6h+30m burn-rate pair, with no human watching a graph.
- **"What changed?" had a one-command answer.** Every change is a Git commit and every deploy is an ArgoCD sync with a timestamp, so the suspect was found 5 seconds after starting step 2.
- **Rollback was boring.** `git revert`, push, sync: 59 seconds from deciding to roll back to the fix running. The revert is in history next to the bad commit.
- **The runbook was followed as written** and covered the case.

## What went badly

1. **The SLI only saw a third of the failures.** The random errors were 500s, 409s and 400s. A server bug that returns 4xx looks like client mistakes to the availability SLI. It still paged here because the 500s alone burned fast enough. A bug that only produced 409s would not have paged at all.
2. **The "Budget left" panel was blank during the incident.** The 1d/3d/28d SLIs and the budget rule ran every 5 minutes, the same length as Prometheus's lookback window, so their values kept dropping out of queries. The same bug made the slow-burn ticket flap during the milestone 2 test. Nobody noticed until a real incident needed the panel.
3. **Finding the deploy needed a terminal.** The dashboard showed *that* errors started, not *what* changed. That cost little here, with one service and one deploy, but it won't scale.
4. **A command typo during mitigation.** `git revert -q` isn't a valid flag. That's 20 seconds lost, harmless here, and a reason to have the exact commands in the runbook, which now has them.

## Action items

| # | Action | Status |
|---|---|---|
| 1 | Mark every ArgoCD sync on the SLO dashboard. Prometheus now scrapes ArgoCD's application controller (`argocd_app_sync_total`), and the dashboard has a **Deploys** annotation. Verified: the next sync showed up. | **Done** in this PR |
| 2 | Run the slow SLO rule groups every 2 minutes, inside the lookback window. The budget series is now continuous. | **Done** in this PR |
| 3 | Decide which 4xx codes the availability SLI should count. Options: count `409`/`429`, which usually mean a server-side problem, as errors; or add a separate alert on a sudden jump in the 4xx share, which catches server bugs without punishing real client errors. | **Done**: the SLI stays 5xx-only, and `DemoApiClientErrorSpike` opens a ticket when 4xx passes 5% of requests for 10 minutes (promtool-tested). The canary check below counts 4xx as well. |
| 4 | Add a post-sync check: after a tenant sync, wait a few minutes and fail loudly (or roll back automatically) if the 5-minute error ratio jumps. That's the job of a progressive delivery tool such as Argo Rollouts with an analysis step. It would have stopped this release before most users saw it. | **Done**: demo-api is a canary `Rollout` with a Prometheus analysis step ([decision #18](../decisions.md)). Re-run below. |

## Follow-up: the same drill, re-run against the fix

Same bad release (`--random-error=true`), same GitOps path, after action item 4 was built. demo-api now releases as a canary: one pod in five gets the new version, and Prometheus checks that pod before anything else changes.

| Time | Event |
|---|---|
| 17:53:49 | ArgoCD syncs bad release `372087d`: one canary pod starts taking 20% of traffic |
| 17:54:51 | First analysis measurement: **44% of the canary's responses fail** (limit: 5%) |
| by 17:55:01 | **Release aborted automatically**; all 5 pods back on the previous version |
| 17:56:04 | ArgoCD shows the app Degraded, because Git still declares the bad version |
| 17:56:50 | Revert `e2c4e12` synced; app Synced and Healthy |

| | First drill | Re-run with canary |
|---|---|---|
| Who stopped the bad release | On-call, after a page | The analysis step, automatically |
| Deploy → errors stopped | 6 min 53 s | 72 s |
| Failed requests | about 494 (about 14% of requests while live) | about 13 (only the canary's share of traffic) |
| Page | Fired after 5 min 30 s | Never fired |
| Human work | Diagnose, revert, sync, under pressure | Revert the commit afterwards, to clear the Degraded status |

A harmless change (`2985510`, a version label on the pods) went through the same canary right after: both analysis runs passed and it reached 100% in about 4 minutes. So the check stops bad releases without blocking good ones.

Request counts come from Prometheus `increase()` over the window, which extrapolates slightly; they're approximate, but the gap is real.

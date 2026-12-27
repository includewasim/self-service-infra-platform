# Self-Service Infrastructure Platform

[![CI](https://github.com/includewasim/self-service-infra-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/includewasim/self-service-infra-platform/actions/workflows/ci.yml)

**A self-service infrastructure catalog that provisions Kubernetes environments through Terraform, delivers them via GitOps, and has an AI guardrail that can actually *block* a risky change before it's ever applied — not just log it.**

Built as a hands-on demonstration of platform engineering fundamentals: least-privilege enforced by construction, GitOps as the true source of truth, and a real extension of a real developer portal (Backstage) rather than a toy demo.

> An engineer requests infrastructure through a form → Terraform provisions it → an AI reviews the plan and can veto it → GitOps delivers it → nothing reaches the live cluster without a merged pull request.

Two self-service templates ship today: **New Microservice Environment** (namespace + least-privilege RBAC + quota) and **New Database** (a namespace-isolated Postgres instance with no public access and auto-generated credentials). Both go through the same review-then-deliver pipeline.

The platform also runs its own reliability layer: Prometheus, Grafana and Alertmanager delivered by ArgoCD, and a demo service with **SLOs, error-budget burn-rate alerts (unit-tested with promtool) and an SLO dashboard**, plus a runbook and a [postmortem from an incident drill](docs/incidents/2026-12-27-demo-api-bad-release.md): a bad release detected in 5½ minutes and rolled back with `git revert` 83 seconds after the page. See [docs/slo/demo-api.md](docs/slo/demo-api.md).

---

## At a glance

Everything below was measured on the running platform, not estimated. Each row links to the evidence.

| What | Result |
|---|---|
| AI guardrail | Blocked 2 high-risk Terraform plans before apply: write access to secrets, and an auto-mounted ServiceAccount token ([proof](#guardrails-by-construction)) |
| Self-healing | Grafana deployment deleted by hand: recreated by ArgoCD in about 5 seconds ([decision #13](docs/decisions.md)) |
| SLO alerting | 23 recording and alert rules, 9 promtool unit tests; mutating the thresholds makes the tests fail ([SLO doc](docs/slo/demo-api.md)) |
| Incident drill | Bad release paged in **5 min 30 s**, rolled back with `git revert` **83 s** after the page; errors stopped as soon as the rollback rolled out ([postmortem](docs/incidents/2026-12-27-demo-api-bad-release.md)) |
| Found by the drill | A real bug in the SLO rules (budget panel blank) and an SLI blind spot (4xx errors not counted), both written up; the bug is fixed |
| Automatic rollback | The same bad release, re-run as a canary: **aborted by itself 72 s after the deploy**, about 13 failed requests instead of about 494, no page. A good release passed both checks ([re-run](docs/incidents/2026-12-27-demo-api-bad-release.md#follow-up-the-same-drill-re-run-against-the-fix), [decision #18](docs/decisions.md)) |
| CI | 6 jobs on every push: Terraform validate, kubeconform, Helm render, promtool tests, shellcheck, guardrail checks |

---

## The problem

Manual, ticket-driven infrastructure provisioning lets mistakes creep in — over-permissioned roles, missing resource limits, config drift between what's declared and what's actually running. This platform makes **the safe way to provision something the only way**, by encoding guardrails into the template itself, not by hoping someone remembers a checklist.

---

## How it's put together

```mermaid
flowchart LR
    subgraph Portal["Self-Service Portal"]
        BS[Backstage]
    end

    subgraph Provision["Provisioning"]
        TF[Terraform]
        AI["AI Guardrail<br/>(Groq API)"]
    end

    subgraph Delivery["GitOps Delivery"]
        GH[(GitHub Repo)]
        ARGO["ArgoCD<br/>ApplicationSet"]
    end

    subgraph Cluster["kind Kubernetes Cluster"]
        NS["Tenant Namespaces<br/>(scoped RBAC + quota,<br/>or isolated Postgres)"]
    end

    BS -->|"renders module,<br/>runs plan"| TF
    TF -->|"plan JSON"| AI
    AI -.->|"risk = HIGH<br/>BLOCKS"| TF
    AI -->|"risk = none/low<br/>approves"| TF
    TF -->|"applies reviewed plan"| Cluster
    TF -->|"exports clean YAML<br/>(secrets excluded)"| GH
    BS -->|"opens PR"| GH
    GH -->|"watched by"| ARGO
    ARGO -->|"auto-discovers &<br/>syncs new tenants"| Cluster

    style AI fill:#f9d5d5,stroke:#c0392b
    style ARGO fill:#d5e8f9,stroke:#2980b9
    style BS fill:#e8d5f9,stroke:#8e44ad
```

### Request lifecycle

```mermaid
sequenceDiagram
    participant Dev as Developer
    participant BS as Backstage
    participant TF as Terraform
    participant AI as AI Guardrail
    participant K8s as kind Cluster
    participant Git as GitHub
    participant Argo as ArgoCD

    Dev->>BS: Fill form (microservice or database template)
    BS->>TF: Render module + terraform plan
    TF->>AI: Send plan JSON for review
    alt Risk: HIGH
        AI-->>BS: BLOCK — pipeline halts, nothing applied
    else Risk: none/low
        AI-->>TF: Approve
        TF->>K8s: terraform apply (exact reviewed plan)
        TF->>BS: Export live resources as clean YAML
        BS->>Git: Open pull request
        Git-->>Dev: PR ready for review
        Dev->>Git: Merge
        Argo->>Git: Poll & discover new tenant folder
        Argo->>K8s: Sync (already-applied resources, now Git-tracked)
    end
```

The `ApplicationSet` shown above is genuinely template-agnostic — it picks up microservice tenants and database tenants through the exact same mechanism, with zero tenant-type-specific ArgoCD configuration.

### Reliability loop

Every deploy and every rollback is a Git commit, and the same commits drive the alerts, the dashboard and the incident response:

```mermaid
flowchart LR
    GIT[(Git: main)] -->|"merge, then sync"| ARGO[ArgoCD]
    ARGO -->|"deploys as a canary<br/>(Argo Rollouts)"| SVC["demo-api<br/>(tenant)"]
    MON -->|"canary error rate<br/>too high: abort"| SVC
    ARGO -->|"deploys itself<br/>(auto-sync, self-heal)"| MON["Prometheus, Grafana,<br/>Alertmanager"]
    SVC -->|"metrics via<br/>ServiceMonitor"| MON
    ARGO -->|"sync events"| MON
    MON -->|"SLO burn rate<br/>14.4x / 6x"| PAGE{{"Page:<br/>DemoApiErrorBudgetBurnFast"}}
    PAGE -->|"runbook:<br/>find last deploy"| ONCALL[On-call]
    ONCALL -->|"git revert"| GIT

    style PAGE fill:#f9d5d5,stroke:#c0392b
    style ARGO fill:#d5e8f9,stroke:#2980b9
```

The dashboard marks every ArgoCD sync, so "what changed just before the errors started?" is answered on the same graph as the errors.

---

## Guardrails, by construction

| Guardrail | How it's enforced |
|---|---|
| No open-ended RBAC | Microservice form offers a fixed checkbox menu (`pods`, `configmaps`, `services`, `deployments`) — `secrets` and write verbs are never options, not validated after the fact |
| No public database access | The database's `Service` is hardcoded to `ClusterIP` — never a form choice. External exposure is structurally impossible, not just discouraged |
| Credentials are never user-supplied | Database passwords are generated by Terraform (`random_password`), never typed in or echoed back anywhere |
| Credentials never reach Git | The database's `Secret` is deliberately excluded from what gets exported — it exists only in the live cluster, never in the public GitOps repo |
| AI review has real authority | Verified twice, on two different template types — a plan requesting write access to secrets was blocked outright; a plan with an unnecessary ServiceAccount token mount was also correctly caught |
| No time-of-check-to-time-of-use gap | `terraform plan` is saved to a file, reviewed, then *that exact file* is applied — never re-planned between review and apply |
| Nothing reaches prod without human eyes | Even though provisioning is fully automated, GitOps delivery is PR-gated — merge is a deliberate human action |
| No arbitrary code execution surface | Custom Backstage actions are purpose-built and typed — no generic "run shell command" action exists in this platform |

**Proof, from an actual blocked run (microservice template):**
```
Error: AI guardrail blocked this change. Risk: HIGH. The plan grants write
permissions on secrets to a role, which violates least-privilege and is a
high-risk pattern. Findings: Role "app-limited-access" allows create,
delete, update on secrets; Role grants write verbs on secret resources,
over-permissioning
```

**Proof, from the database template's real first run (a genuine finding, not a contrived test):**
```
Error: AI guardrail blocked this change. Risk: HIGH. ... StatefulSet
automatically mounts the default ServiceAccount token, granting
cluster-wide RBAC access to the pod.
```
Fixed by setting `automount_service_account_token = false` on the pod spec — a real, unprompted security finding the guardrail surfaced on its own.

---

## Tech stack

| Layer | Tool | Why |
|---|---|---|
| Local Kubernetes | `kind` (2 nodes, `scripts/cluster-up.sh`) | Real cluster, zero cost, fully disposable |
| Monitoring | `kube-prometheus-stack` (Prometheus, Alertmanager, Grafana), delivered by ArgoCD | Every tenant can opt in to metrics with one `ServiceMonitor` file |
| SLOs | Prometheus recording rules + multiwindow burn-rate alerts, promtool unit tests, Grafana dashboard as code | Alerts tied to the error budget, not arbitrary thresholds; tested before they ship |
| Progressive delivery | Argo Rollouts, delivered by ArgoCD | New versions get 20% of traffic first; a Prometheus check on the canary pod aborts bad releases automatically |
| IaC | Terraform (`kubernetes` + `random` providers) | Plan/diff workflow; teaches the underlying API objects directly rather than hiding them behind CRDs |
| GitOps delivery | ArgoCD + `ApplicationSet` | Git as the single source of truth; new tenants auto-discovered across both template types, zero hand-written per-tenant config |
| Developer portal | Backstage (Node 22, Yarn 4) | Self-service catalog; extended with four custom scaffolder actions |
| AI guardrail | Groq API, `openai/gpt-oss-20b` (OpenAI-compatible) | Reviews every Terraform plan pre-apply; free tier, fast inference |
| Database | PostgreSQL 16 (`postgres:16-alpine`), StatefulSet + PVC | Real, stateful, functionally verified — not a mock |
| Host | AWS EC2 (Ubuntu, `c7i-flex.large`) | The VM everything runs on — everything *on* it is local/zero additional cost |

---

## Prerequisites

- A Linux VM or machine (built on Ubuntu 24.04, EC2 `c7i-flex.large` — 2 vCPU / 3.7GB RAM was tight; added a 4GB swap file to absorb Backstage's build-time memory spikes)
- Docker
- `kubectl`
- Terraform
- Node.js 22, Yarn 4.4.1 (via Corepack)
- A GitHub Personal Access Token with **`repo`** scope (classic PAT — verify the scope actually attached via the `x-oauth-scopes` response header, not just what you think you checked in the UI)
- A free Groq API key ([console.groq.com](https://console.groq.com) — no card required)

---

## Quick start (cluster, ArgoCD, monitoring, tenants)

```bash
scripts/cluster-up.sh                     # kind + ArgoCD + monitoring + tenant ApplicationSet
scripts/argocd-sync.sh tenant-demo-api    # the human sync step for a tenant
```

The script is idempotent, pins the ArgoCD version, and prints how to open Grafana, Prometheus and the ArgoCD UI. `PLATFORM_REVISION=<branch>` points ArgoCD at a branch, which is how a change is tested before it's merged. Backstage (step 5 below) is still started by hand.

## Setting it up from scratch

### 1. Local Kubernetes cluster
```bash
kind create cluster --name platform-dev
kubectl cluster-info --context kind-platform-dev
```

### 2. Golden-path Terraform module (the hand-written reference every later phase was built to match)
```bash
cd terraform-golden-path
terraform init
terraform plan
terraform apply
```

### 3. ArgoCD — must use `--server-side` (client-side apply hits a CRD annotation size limit on the `ApplicationSet` CRD)
```bash
kubectl create namespace argocd
kubectl apply -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml \
  --server-side
```

### 4. GitOps handoff + ApplicationSet
```bash
kubectl apply -f gitops-manifests/team-alpha/
kubectl apply -f argocd-apps/tenant-appset.yaml
```

### 5. Backstage
```bash
cd backstage
export GITHUB_TOKEN=your_token_here
export GROQ_API_KEY=your_key_here
yarn install
yarn start
```

---

## Verifying it actually works

**Microservice tenant — RBAC boundary:**
```bash
kubectl auth can-i list secrets --namespace <tenant> \
  --as=system:serviceaccount:<tenant>:app-service-account
# no

kubectl auth can-i list pods --namespace <tenant> \
  --as=system:serviceaccount:<tenant>:app-service-account
# yes
```

**Database tenant — functional proof, not just "pod is running":**
```bash
kubectl exec -n <db-name> <db-name>-postgres-0 -- \
  psql -U appuser -d <db-name> -c "SELECT 1;"
# ?column?
# ----------
#         1
# (1 row)
```

**Monitoring: the demo tenant is scraped and serving traffic:**
```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090 &
curl -sG localhost:9090/api/v1/query --data-urlencode 'query=up{namespace="demo-api"}'
# one result per demo-api pod, value "1"
curl -sG localhost:9090/api/v1/query \
  --data-urlencode 'query=histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{namespace="demo-api"}[5m])))'
# p95 latency in seconds (about 0.005 on a laptop)
```

**Monitoring heals itself:**
```bash
kubectl -n monitoring delete deploy kube-prometheus-stack-grafana
kubectl -n monitoring get deploy kube-prometheus-stack-grafana   # back within seconds, recreated by ArgoCD
```

**SLO alerts: unit tests, then a live page:**
```bash
scripts/test-slo-rules.sh
# SUCCESS: 23 rules found ... SUCCESS (9 tests)

# Send deliberate 500s for 6 minutes, then watch the page alert go pending -> firing
kubectl -n demo-api exec deploy/traffic-generator -- sh -c \
  'end=$(( $(date +%s) + 360 )); while [ $(date +%s) -lt $end ]; do curl -s -o /dev/null http://demo-api:9898/status/500; sleep 0.3; done'
curl -sG localhost:9090/api/v1/query --data-urlencode 'query=ALERTS{alertname="DemoApiErrorBudgetBurnFast"}'
```

**Canary releases abort bad versions by themselves:**
```bash
# On a branch (PLATFORM_REVISION=<branch> scripts/cluster-up.sh), add --random-error=true to the
# podinfo command in gitops-manifests/demo-api/rollout.yaml, commit, push, then:
scripts/argocd-sync.sh tenant-demo-api
kubectl -n demo-api get rollout demo-api -w
# Progressing ... then Degraded: RolloutAborted, about a minute after the sync
kubectl -n demo-api get analysisrun
# the canary-error-rate run shows Failed, with the measured error ratio
```

**Confirm ArgoCD auto-discovered a merged tenant, no manually-written `Application`:**
```bash
kubectl get applications -n argocd
```

---

## Ports

| Service | Port |
|---|---|
| Backstage frontend | 3000 |
| Backstage backend | 7007 |
| ArgoCD UI (via `kubectl port-forward`) | 8080 |
| Grafana (via `kubectl port-forward`) | 3001 |
| Prometheus (via `kubectl port-forward`) | 9090 |
| Postgres (in-cluster only, `ClusterIP`) | 5432 |

---

## Repository structure

| Folder | Purpose |
|---|---|
| `terraform-golden-path/` | The original hand-written Terraform module — namespace + scoped RBAC + quota. The reference implementation everything else was built to match. |
| `gitops-manifests/` | Source of truth ArgoCD watches. One subfolder per tenant, regardless of which template created it. |
| `argocd-apps/` | ArgoCD `Application` and `ApplicationSet` definitions, including the `monitoring` platform app. |
| `platform/monitoring/` | Helm values for the monitoring stack, tuned for kind. |
| `platform/argo-rollouts/` | Helm values for the Argo Rollouts controller. |
| `cluster/`, `scripts/` | kind cluster config, the bootstrap script, the tenant sync helper and the SLO rule test runner. |
| `slo/tests/` | promtool unit tests for the SLO alert rules. |
| `docs/slo/` | SLO definitions and alert policy. |
| `docs/runbooks/`, `docs/incidents/` | What to do when each alert fires, and postmortems. |
| `backstage-templates/new-microservice/` | The microservice self-service template. |
| `backstage-templates/new-database/` | The database self-service template. |
| `backstage/` | The Backstage application itself, including the four custom scaffolder actions (`terraform:plan-review`, `terraform:apply`, `terraform:export-manifests`, `database:export-manifests`). |
| `docs/` | [Architecture decisions and tradeoffs](docs/decisions.md) — why Terraform over Crossplane, why the credentials Secret is excluded from Git, why one shared AI prompt covers both template types, and more. |

---

## Things learned the hard way

- **`kubectl apply` without `--server-side` silently fails on large CRDs.** ArgoCD's `ApplicationSet` CRD exceeds the 256KB `last-applied-configuration` annotation limit that client-side apply relies on — the install partially succeeds with no obvious top-level error, and the failure only surfaces later as a crashing controller.
- **GitHub's Git Data API returns 404, not 403, for insufficient token scope.** A token missing the `repo` scope can still read public repo metadata successfully, making the *real* cause of a failed blob-creation call look like a routing problem instead of a permissions one.
- **Environment variables only load at process start.** Restarting a backend after exporting a new token doesn't help if the export happened in a different terminal, or after the process was already running — verify via `/proc/<pid>/environ`, not just `echo $VAR`.
- **GitOps folder structure has to be decided before the first tenant, not after.** Retrofitting a flat `gitops-manifests/*.yaml` layout into a per-tenant subfolder structure (required for an `ApplicationSet` git generator) meant a one-time manual migration and temporarily orphaned ArgoCD ownership.
- **A guardrail's prompt inherits the blind spots of whatever it was first written for.** The AI reviewer's prompt, written entirely around the microservice template's threat model, initially flagged the database template's own credentials Secret as a violation — a false positive that only surfaced because a second, structurally different template actually got built and tested against it, not assumed correct from the first template's success.
- **A passing test suite can still miss a broken alert.** The first SLO tests still passed when the 14.4× page threshold was changed to 50×, because one outage tripped several alert windows at once. Two tests that each trip exactly one window fixed it; every threshold mutation now fails a test.
- **A rule that runs as often as Prometheus's lookback window will have gaps.** Slow SLO rules evaluated every 5 minutes kept vanishing from queries, because 5 minutes is also how far back an instant query looks. Nobody noticed until the incident drill needed the "budget left" panel. They run every 2 minutes now.
- **Resource limits are guesses until something gets OOMKilled.** Grafana's 256Mi limit looked fine and died at 253Mi on first start. The fix went through Git like any other change, and ArgoCD applied it in about 20 seconds.
- **A generic action is worth checking for before writing a specialized one.** Two of the three actions the database template needed already existed, unmodified — `terraform:plan-review` and `terraform:apply` had no hardcoded assumptions about resource shape at all. Only the export step, which genuinely differs per template, needed new code.

---

## AI assistant disclosure

Parts of this project — code generation, debugging assistance, and documentation drafting — were built with help from Claude (Anthropic), used alongside my own architecture decisions, code, hands-on testing, and verification against actual command output at each step.

---

## Author

Wasim Khan 

# Self-Service Infrastructure Platform

**A self-service infrastructure catalog that provisions Kubernetes environments through Terraform, delivers them via GitOps, and has an AI guardrail that can actually *block* a risky change before it's ever applied — not just log it.**

Built as a hands-on demonstration of platform engineering fundamentals: least-privilege enforced by construction, GitOps as the true source of truth, and a real extension of a real developer portal (Backstage) rather than a toy demo.

> An engineer requests infrastructure through a form → Terraform provisions it → an AI reviews the plan and can veto it → GitOps delivers it → nothing reaches the live cluster without a merged pull request.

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
        NS["Tenant Namespaces<br/>(scoped RBAC + quota)"]
    end

    BS -->|"renders module,<br/>runs plan"| TF
    TF -->|"plan JSON"| AI
    AI -.->|"risk = HIGH<br/>BLOCKS"| TF
    AI -->|"risk = none/low<br/>approves"| TF
    TF -->|"applies reviewed plan"| Cluster
    TF -->|"exports clean YAML"| GH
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

    Dev->>BS: Fill form (tenant, quota, RBAC allow-list)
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

Every arrow above is a real, tested integration — not an aspirational diagram. The "risk = HIGH blocks" path was verified by deliberately submitting a plan requesting write access to secrets and confirming the pipeline halted before `terraform apply` ran.

---

## Guardrails, by construction

| Guardrail | How it's enforced |
|---|---|
| No open-ended RBAC | Self-service form offers a fixed checkbox menu (`pods`, `configmaps`, `services`, `deployments`) — `secrets` and write verbs are never options, not validated after the fact |
| AI review has real authority | Verified empirically — a plan requesting `create/delete/update` on secrets was correctly flagged and the pipeline stopped, zero resources created |
| No time-of-check-to-time-of-use gap | `terraform plan` is saved to a file, reviewed, then *that exact file* is applied — never re-planned between review and apply |
| Nothing reaches prod without human eyes | Even though provisioning is fully automated, GitOps delivery is PR-gated — merge is a deliberate human action |
| No arbitrary code execution surface | Custom Backstage actions are purpose-built (`terraform:plan-review`, `terraform:apply`, `terraform:export-manifests`) — no generic "run shell command" action exists in this platform |

**Proof, from an actual blocked run:**
```
Error: AI guardrail blocked this change. Risk: HIGH. The plan grants write
permissions on secrets to a role, which violates least-privilege and is a
high-risk pattern. Findings: Role "app-limited-access" allows create,
delete, update on secrets; Role grants write verbs on secret resources,
over-permissioning
```

---

## Tech stack

| Layer | Tool | Why |
|---|---|---|
| Local Kubernetes | `kind` | Real cluster, zero cost, fully disposable |
| IaC | Terraform (`kubernetes` provider) | Plan/diff workflow; teaches the underlying API objects directly rather than hiding them behind CRDs |
| GitOps delivery | ArgoCD + `ApplicationSet` | Git as the single source of truth; new tenants auto-discovered, zero hand-written per-tenant config |
| Developer portal | Backstage (Node 22, Yarn 4) | Self-service catalog; extended with two custom scaffolder actions |
| AI guardrail | Groq API, `openai/gpt-oss-20b` (OpenAI-compatible) | Reviews every Terraform plan pre-apply; free tier, fast inference |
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

Submit a request through the self-service template, then confirm the guardrail enforced least-privilege — the same check run at every phase of this build, not just claimed:

```bash
kubectl auth can-i list secrets --namespace <tenant> \
  --as=system:serviceaccount:<tenant>:app-service-account
# no

kubectl auth can-i list pods --namespace <tenant> \
  --as=system:serviceaccount:<tenant>:app-service-account
# yes
```

Confirm ArgoCD picked up a merged tenant automatically, with no manually-written `Application`:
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

---

## Repository structure

| Folder | Purpose |
|---|---|
| `terraform-golden-path/` | The original hand-written Terraform module — namespace + scoped RBAC + quota. The reference implementation everything else was built to match. |
| `gitops-manifests/` | Source of truth ArgoCD watches. One subfolder per tenant. |
| `argocd-apps/` | ArgoCD `Application` and `ApplicationSet` definitions. |
| `backstage-templates/` | The Backstage software template (`template.yaml` + Terraform skeleton). |
| `backstage/` | The Backstage application itself, including the three custom scaffolder actions. |
| `docs/` | [Architecture decisions and tradeoffs](docs/decisions.md) — why Terraform over Crossplane, why ArgoCD over manual deploys, and more. |

---

## Things learned the hard way

- **`kubectl apply` without `--server-side` silently fails on large CRDs.** ArgoCD's `ApplicationSet` CRD exceeds the 256KB `last-applied-configuration` annotation limit that client-side apply relies on — the install partially succeeds with no obvious top-level error, and the failure only surfaces later as a crashing controller.
- **GitHub's Git Data API returns 404, not 403, for insufficient token scope.** A token missing the `repo` scope can still read public repo metadata successfully, making the *real* cause of a failed blob-creation call look like a routing problem instead of a permissions one. Check `x-oauth-scopes` directly rather than trusting what you remember checking.
- **Environment variables only load at process start.** Restarting a backend after exporting a new token doesn't help if the export happened in a different terminal, or after the process was already running — always verify via `/proc/<pid>/environ`, not just `echo $VAR` in your current shell.
- **A dev server binding to `0.0.0.0` isn't automatic just because you set `HOST=0.0.0.0`.** Some tools derive their bind address from a config value like `baseUrl` instead, silently ignoring the environment variable — worth confirming from the actual startup log, not assumed from the flag you passed.
- **GitOps folder structure has to be decided before the first tenant, not after.** Retrofitting a flat `gitops-manifests/*.yaml` layout into a per-tenant subfolder structure (required for an `ApplicationSet` git generator) meant a one-time manual migration and temporarily orphaned ArgoCD ownership — cheap to do early, more disruptive once "production" tenants exist.

---

## AI assistant disclosure

Parts of this project — code generation, debugging assistance, etc — were built with help from Claude (Anthropic), used alongside my own architecture decisions, hands-on testing, and verification against actual command output at each step.

---

## Author

Wasim Khan — built as a portfolio project

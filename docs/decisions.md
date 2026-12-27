# Architecture Decisions

This document explains *why* things were built the way they were — the alternative considered, the tradeoff made, and (where relevant) what actually happened when the decision was tested against reality. It's written to be read on its own, without needing to read the code first.

---

## 1. Plain Terraform, not Crossplane

**Decision:** Provisioning uses Terraform's `kubernetes` provider directly, applied by a Backstage-triggered action. No Crossplane.

**Context:** The original architecture plan named Crossplane + Terraform as the provisioning layer. That changed during the build.

**Why:** The build's first real milestone — the "golden path by hand" phase — existed specifically to teach what's happening underneath every later layer of automation, before any of it exists. Terraform's `plan`/`apply` workflow against the plain Kubernetes API gives a direct, inspectable mapping: one Terraform resource block, one Kubernetes object, no intermediate abstraction. Crossplane is a legitimate and more powerful tool for provisioning *cloud* resources (real AWS RDS, IAM, etc.) via Kubernetes-native CRDs — but introducing it here would have meant learning Crossplane's own control-plane model at the same time as learning the underlying Kubernetes RBAC model, which works against the explicit "explain before generate, understand before automate" goal this project was built around.

**Tradeoff accepted:** If this platform later needs to provision *real* AWS infrastructure (not just in-cluster Kubernetes objects), Crossplane becomes the stronger case again — its CRD model is specifically built for that. This is an honest scope boundary, not an oversight: the project stayed local/zero-cost by design, so the case for Crossplane's cloud-provisioning strength never actually arose.

---

## 2. Terraform provisions, then hands ownership to ArgoCD via a label

**Decision:** Terraform creates a resource once. From that point forward, ArgoCD — not Terraform — is the tool that reconciles the live cluster to match Git. The handoff is marked by a single label: `platform.io/managed-by: terraform` → `argocd`.

**Alternative considered:** Let Terraform keep managing the resources permanently, with ArgoCD layered on top.

**Why this lost:** Two tools both claiming ownership of the same live objects is a real, observed failure mode — not a hypothetical one. It surfaced directly during this build: re-running `kubectl apply` with a different apply mechanism (`--server-side` vs. client-side) on the *same* objects produced explicit field-ownership conflicts from Kubernetes itself (`Apply failed with 1 conflict: conflict with "kubectl-client-side-apply"`). That's the same category of problem, one layer down, as two orchestration tools disagreeing about who's in charge. GitOps's core promise — "what's in Git is what's running, no exceptions" — breaks the moment a second system can silently overwrite what Git declares.

**How it's proven, not just claimed:** After the handoff, `kubectl auth can-i list secrets ...` was re-run against the same ServiceAccount and still correctly returned `no` — confirming that changing *who manages* an object didn't quietly weaken *what it enforces*. This was re-confirmed again on the database tenant after its own ownership handoff — the live Postgres instance stayed healthy and queryable across the sync.

---

## 3. ArgoCD (GitOps), not manual `kubectl apply`

**Decision:** All cluster state, after initial provisioning, is delivered via ArgoCD watching a Git repo.

**Why:** `kubectl apply` is imperative — there's no plan, no diff, no record of *intended* state independent of *current* state. Git-as-source-of-truth means any drift (someone changing something by hand, a partial apply, a rollback) is detectable and self-correcting, because ArgoCD continuously reconciles toward what Git says should exist rather than what happened to get applied at some point in the past.

**Real friction hit and resolved:** ArgoCD's official install manifest exceeds Kubernetes' 256KB annotation limit for the `ApplicationSet` CRD when applied with the default client-side `kubectl apply` — a genuinely undocumented-feeling failure mode (`metadata.annotations: Too long`) that silently drops one CRD while the rest of the install appears to succeed. Fixed by using `--server-side`, which tracks field ownership without stuffing the whole prior config into an annotation. Worth knowing before hitting it cold in a real deployment.

---

## 4. `ApplicationSet`, not one hand-written `Application` per tenant

**Decision:** A single `ApplicationSet` with a Git-directory generator auto-creates one ArgoCD `Application` per tenant folder under `gitops-manifests/`.

**Alternative considered:** Manually write and commit a new `Application` YAML every time a tenant is provisioned.

**Why this lost:** That would reintroduce a manual step at the exact last mile of a platform whose entire premise is removing manual steps. A self-service form that still requires someone to hand-author ArgoCD config isn't actually self-service.

**Real bug hit along the way:** The original Phase 3 tenant (`team-alpha`) had its manifests sitting flat inside `gitops-manifests/`, not inside a per-tenant subfolder — an inconsistency between how the first tenant and later, template-generated tenants were structured. The `ApplicationSet`'s Git generator (`gitops-manifests/*`) matches *subdirectories* by design, so `team-alpha` was structurally invisible to it until manually migrated into `gitops-manifests/team-alpha/`. This was a genuine oversight, not a deliberate design choice — worth naming honestly, since spotting and fixing it (via controller log inspection, not guesswork) is itself a demonstration of debugging discipline.

**Proven generic, not just working for one template:** When the second template (database) shipped, its tenants (`db-test-1`) were picked up by the *exact same* `ApplicationSet` with zero changes — confirming the delivery mechanism was genuinely template-agnostic, not something that happened to work for one resource shape.

---

## 5. Two purpose-built Backstage actions per concern, not one generic "run shell" action

**Decision:** `terraform:plan-review`, `terraform:apply`, `terraform:export-manifests`, and `database:export-manifests` are each narrowly scoped custom scaffolder actions with typed inputs. No generic "execute arbitrary command" action exists anywhere in the platform.

**Why:** Backstage's built-in action set deliberately excludes free-form shell execution — letting a self-service form template run arbitrary commands would undermine every other guardrail in the system; a malicious or malformed template could do anything the Backstage backend process can do. Purpose-built actions with typed, validated inputs (`workingDirectory`, `tenantName`, `dbName`) keep the blast radius of "what a template can cause to happen" bounded and auditable.

**Decision refined when the second template shipped:** `terraform:plan-review` and `terraform:apply` turned out to already be fully generic — neither one has any hardcoded knowledge of *what kind* of resources it's reviewing or applying. Rather than write duplicate versions for the database template (which would have been identical code under a different name), both templates share those two actions unchanged. Only `export-manifests` genuinely needed template-specific logic, since the two templates produce structurally different resource sets — so a new `database:export-manifests` action was written for that one concern. This is the correct amount of reuse: shared where the logic is truly identical, separate where the logic is truly different.

---

## 6. Plan is saved to a file, then applied — never re-planned

**Decision:** `terraform:plan-review` runs `terraform plan -out=tfplan`, reviews *that specific plan file*, and `terraform:apply` later runs `terraform apply tfplan` — consuming the exact same file, not generating a fresh plan.

**Why:** This closes a real time-of-check-to-time-of-use (TOCTOU) gap. If the review step and the apply step each ran their own independent `terraform plan`, there's a window — however small — where cluster state could shift between the two, meaning what got *reviewed* and what got *applied* are not provably the same thing. Saving the plan to disk and consuming that exact artifact makes the guarantee mechanical rather than probabilistic: the AI guardrail's approval is an approval of the literal bytes that get applied, full stop.

---

## 7. The AI guardrail blocks, it doesn't just log

**Decision:** When the plan review returns `risk_level: "high"`, the pipeline throws and halts. `terraform:apply` never runs. Every downstream step (export, publish) is skipped.

**Alternative considered:** Log the finding, let apply proceed anyway (an "advisory" mode).

**Why this lost:** An advisory-only guardrail is a report generator, not a guardrail — it's indistinguishable from not having one, from the point of view of what actually reaches the cluster. This project's stated design principle throughout — "the safe way to provision something is the *only* way, not a rule someone has to remember to follow" — only holds if the guardrail has real veto power, not just a voice.

**Verified, not assumed — twice, on two different template types:**
- A deliberately crafted risky *microservice* plan (write access to `secrets`) was submitted through the real pipeline. The guardrail correctly identified it and the pipeline halted before the corresponding namespace was ever created.
- The *database* template's first real run was itself unintentionally a second block-path test: the guardrail correctly flagged a genuine issue (the StatefulSet's default ServiceAccount token mount, an unnecessary privilege for a workload with no need to call the Kubernetes API) — but also raised a false positive (flagging the database's own credentials Secret as risky, based on a prompt written entirely around the microservice template's threat model). Both were fixed — one in Terraform, one in the shared prompt — and the next run passed cleanly with the real issue resolved and the false positive gone. See decision #12.

**Provider choice — Groq, not a paid API:** The original plan called for the Claude API specifically. That would have introduced a real, small, per-call cost, which conflicted with this project's explicit zero-cost constraint. Groq's OpenAI-compatible API (used with the standard `openai` SDK, pointed at a different base URL) offers a genuinely free tier with no card required, at the cost of using an open-weight model (`openai/gpt-oss-20b`) rather than a frontier closed model. For a structured, narrowly-scoped classification task like "does this Terraform plan violate least-privilege," this tradeoff held up in practice — the model correctly distinguished a real privilege-escalation risk from a benign pattern once the prompt was refined to describe both.

---

## 8. RBAC permissions are a fixed checkbox menu, not free text

**Decision:** The microservice form's "which resources can this ServiceAccount read" field is a `type: array` with a hardcoded `enum` (`pods`, `configmaps`, `services`, `deployments`) rendered as checkboxes. There is no way to type in `secrets`, because there is no text field.

**Alternative considered:** A free-text or open list, validated after submission.

**Why this lost:** Post-submission validation is a *rule someone has to remember to enforce correctly, every time* — exactly the failure mode this whole platform exists to eliminate. A constrained enum is a guardrail enforced by the type system and the UI itself, before the request is even a valid submission. This is the same principle as the Role's fixed verb list (`get`, `list`, `watch`) — not exposed as a form choice at all, because some guardrails shouldn't be configurable by the requester in the first place.

---

## 9. Manual ArgoCD sync policy, not automated

**Decision:** Every `Application` and the `ApplicationSet`'s generated Applications use `syncPolicy: {}` — empty, meaning sync only happens when a human clicks "Sync," never automatically on Git changes.

**Why:** Given `terraform:apply` already runs with `-auto-approve` (no human types "yes" before infrastructure changes happen), keeping the *delivery* side manual preserves at least one human checkpoint in the overall pipeline. This is a deliberate, conservative choice for a project still being built and tested — a production version of this platform, once trust in the pipeline is well-established, might reasonably flip this to automated sync. Documented here as a live tradeoff, not a permanent stance.

---

## 10. Pull-request-gated publish, not a direct push to `main`

**Decision:** The scaffolder's final step uses `publish:github:pull-request`, not `publish:github` (which would create commits directly on the default branch).

**Why:** This is the one deliberate manual checkpoint placed at the exact point where full automation (`-auto-approve`'d Terraform) had already removed one. Opening a PR — with the AI guardrail's actual risk assessment embedded in the PR description — means a human reviewer sees *why* a change was judged safe, not just a green checkmark, before it becomes part of the GitOps source of truth ArgoCD acts on.

---

## 11. A workload's own credentials Secret is deliberately excluded from GitOps export — but nothing else is

**Decision:** `database:export-manifests` exports the `Namespace`, `ResourceQuota`, `StatefulSet`, and `Service` for a database tenant — but never the `Secret` holding its Postgres credentials. The Secret is created once by Terraform and lives only in the cluster.

**Why:** A Kubernetes `Secret`'s value is base64-*encoded*, not encrypted — trivially reversible by anyone with read access to the manifest. This platform's GitOps repo is public. Exporting a live database password into a public GitHub repository, even inside a "clean" YAML file, would mean permanently leaking real credential material into git history — a much worse outcome than the inconvenience of managing that one resource type out-of-band.

**How the omission stays honest, not silent:** The PR description for a database request explicitly states the Secret is intentionally absent and why — a reviewer seeing 4 files instead of the "expected" 5 should read that as deliberate, not as a failure partway through the pipeline. A guardrail that quietly does less than expected, with no explanation, erodes trust in every other guardrail around it.

**Scope boundary, stated honestly:** This is a workable pattern for a single-cluster demo, but it isn't a real secrets-management story — a production version of this platform would need a proper secrets backend (External Secrets Operator, Vault, or similar) rather than "the platform's own Terraform state is the only record of what the password is."

---

## 12. One shared AI-review prompt across template types, refined after a real false positive

**Decision:** Both templates use the same `terraform:plan-review` action and the same underlying prompt — but the prompt was rewritten, after real testing exposed a gap, to explicitly describe the legitimate resource shapes of *both* template types rather than assuming every plan looks like the microservice template's.

**What happened:** The database template's first real end-to-end run was correctly blocked — but for the wrong combination of reasons. The guardrail correctly caught a real issue (an unnecessary default ServiceAccount token mount on the Postgres pod) but also incorrectly flagged the database's own credentials Secret as a violation, because the original prompt's only frame of reference was "a Role reading secrets is bad" — a rule written for a threat model the database template doesn't share.

**Why fix the prompt instead of writing a second one:** The alternative — a separate prompt per template type — would have meant maintaining two overlapping definitions of "risky," with the two drifting apart over time as either was tweaked in isolation. A single prompt that explicitly names the legitimate shape of *each* template type keeps the guardrail's judgment consistent and centrally auditable, at the cost of that prompt needing to grow slightly as new template types are added. Chosen deliberately as the more maintainable path, verified by re-running the exact same test after the fix and confirming both the false positive disappeared and the real issue (once fixed in Terraform) no longer triggered.

---

## 13. Monitoring is a platform component: ArgoCD auto-syncs it, tenants stay manual

**Decision:** `argocd-apps/monitoring.yaml` deploys `kube-prometheus-stack` (chart version pinned) with `automated` sync, `prune` and `selfHeal`. Tenant Applications keep the manual sync from decision #9.

**Why the exception to #9:** #9 exists because tenant changes come from a self-service form, and `terraform:apply` already runs without a human typing "yes". Monitoring changes don't come from a form. They come from a reviewed pull request to this repo, so the merge is already the human checkpoint. Monitoring also has to fix itself: if someone deletes or edits Prometheus by hand, the thing that would have told you about it is gone. `selfHeal` puts it back.

**How it's proven, not just claimed:** on the first run Grafana was OOM-killed at its 256Mi limit (it peaked at ~253Mi). The fix was a one-line values change pushed to Git; ArgoCD rolled it out within about 20 seconds with no manual step. Then the Grafana Deployment was deleted by hand with `kubectl delete`, and ArgoCD recreated it 5 seconds later.

**Values live in Git, the chart lives upstream:** the Application uses two sources, the upstream Helm chart and this repo's `platform/monitoring/values.yaml` (`$values` ref). That avoids vendoring 6,500 lines of rendered chart while keeping every setting reviewed in Git. CI renders the chart with those values, at the version read from the Application itself, so a bad value fails the pull request instead of the sync.

**Tuned for kind, and says so:** kind runs etcd, the scheduler, the controller manager and kube-proxy bound to localhost inside the node container, so Prometheus can't reach them. Their scrapes and alert rules are disabled instead of leaving alerts that fire forever, because an alert that is always firing teaches people to ignore alerts. A real cluster would turn them back on.

---

## 14. Grafana's admin password is generated at bootstrap, never committed

**Decision:** `scripts/cluster-up.sh` creates a `grafana-admin` Secret with a random password, and the chart reads it through `grafana.admin.existingSecret`.

**Alternative considered:** The chart's default (`prom-operator`), or a password in `values.yaml`.

**Why this lost:** This repo is public. A default or committed password is a known password. Letting the chart generate one isn't good either: under ArgoCD the chart is re-rendered on every sync, a new random value would show up as drift each time. Creating it once, outside Git, follows the same rule as decision #11: credentials exist only in the live cluster.

---

## 15. Tenants opt in to monitoring with a `ServiceMonitor`, and the demo service is podinfo

**Decision:** Prometheus selects `ServiceMonitor`, `PodMonitor` and rule objects from every namespace (`*SelectorNilUsesHelmValues: false`). A tenant gets scraped by shipping one `ServiceMonitor` in its folder, as `gitops-manifests/demo-api/` does. The demo service is [podinfo](https://github.com/stefanprodan/podinfo), with a small traffic generator next to it.

**Why podinfo instead of writing a service:** the next milestones (SLOs, burn-rate alerts, an incident drill) need a service with real request-latency histograms and a way to make it fail on purpose. podinfo has both and is widely used for exactly this, so the work goes into the reliability layer rather than into an app nobody will read. It runs with the same hardening as the database template: non-root, read-only root filesystem, all capabilities dropped, no service account token.

**Honest gap:** `demo-api` was written by hand, not generated by a Backstage template. A "service with monitoring" template that adds the `ServiceMonitor` automatically is the natural next template.

---

## 16. Alert on error-budget burn rate, not on error-rate thresholds

**Decision:** demo-api has two SLOs (99.5% availability, 99% of requests under 250 ms, both over 28 days) and alerts on how fast their error budgets are being spent, using multiwindow, multi-burn-rate rules from Google's *SRE Workbook*. A page fires at 14.4x burn over 1h+5m or 6x over 6h+30m. A ticket opens at 3x over 1d+2h or 1x over 3d+6h. Full write-up in [docs/slo/demo-api.md](slo/demo-api.md).

**Alternative considered:** a plain threshold such as "error rate above 1% for 5 minutes".

**Why this lost:** a threshold has no idea how much failure the service can afford. It pages on a 3-minute blip that costs almost nothing, and stays quiet through a steady 0.8% error rate that quietly uses up the month's budget. Burn rate ties every alert to the SLO: a page means the budget will be gone within days, a ticket means it will run out this window. The short window in each pair is what makes the alert stop once the problem is fixed. A 1h window alone keeps firing for up to an hour after recovery.

**How it's proven, not just claimed:** seven promtool unit tests feed the rules synthetic traffic: healthy, a 20% outage, a slow 1% leak, a latency regression, no traffic, a short sharp outage and a steady 5% leak. The first version of the tests passed even with the 14.4x threshold changed to 50x, because the 20% outage also tripped the 6x rule. That gap was found by deliberately breaking the rules. Two targeted tests were added, one that only the 1h rule can catch and one that only the 6h rule can catch, and each broken copy now fails the test meant for it. On the live cluster, 500 errors injected at about 25% of traffic moved the page from pending to firing about 6 minutes after they started, and it reached Alertmanager.

---

## 17. A tenant ships its own SLO rules and dashboard

**Decision:** `slo-rules.yaml` (a `PrometheusRule`) and `slo-dashboard.yaml` (a Grafana dashboard `ConfigMap`) live in the tenant's GitOps folder, next to the Deployment they describe. Prometheus picks up rules from every namespace (decision #15) and Grafana's sidecar loads labelled dashboards from every namespace.

**Why:** the SLO is part of the service's contract, so it changes in the same pull request as the service. If the rules lived in the monitoring stack's values, a change to demo-api's paths or probes would need a second change somewhere else, and the two would drift. The dashboard reads the recording rules, not raw metrics, so the panels and the alerts can't disagree about what counts as an error.

**What it cost:** `PrometheusRule` wraps the rule groups in Kubernetes metadata, and promtool only understands plain rule files. `scripts/test-slo-rules.sh` extracts the groups with yq before testing. That's one more moving part, accepted because the alternative was keeping two copies of the rules.

---

## 18. Canary releases with automatic abort (Argo Rollouts), not more alerts

**Decision:** demo-api is a `Rollout`, not a `Deployment`. Each new version gets one pod in five (20% of traffic), an `AnalysisTemplate` asks Prometheus for that pod's share of non-2xx/3xx responses, and anything at or above 5% aborts the release. Then 60%, the same check, then 100%. The Argo Rollouts controller is a platform component delivered by ArgoCD with auto-sync, like monitoring (decision #13).

**Why:** the 2026-12-27 drill showed the alerting worked, and that it was still too slow for a bad release: 5½ minutes to page, about 494 failed requests, a human needed to stop it. A tighter alert would only page sooner. A canary stops the damage itself and limits it to the canary's share of traffic. Re-running the same drill against the canary: aborted 72 seconds after the deploy, about 13 failed requests, no page. A harmless release passed both checks and reached 100% in about 4 minutes, so the check doesn't block good changes.

**Why this check:** it compares only the canary's pods (Prometheus keeps the `rollouts-pod-template-hash` pod label), and it counts 4xx too, unlike the availability SLI: the drill's bad release returned 400s and 409s. On this service real traffic only hits valid paths, so a new version raising 4xx is the new version's fault. No traffic also fails the check, because a canary that served nothing proved nothing.

**What it cost:**
- Traffic splits by pod count, because there is no service mesh or ingress to split by percentage. That needs 5 replicas for a clean 20%, and steps can only move in fifths.
- A release now takes about 4 minutes instead of seconds.
- An abort protects users but leaves Git declaring the bad version, so ArgoCD shows the app Degraded until someone reverts the commit. That's deliberate: Git stays the source of truth, and a Degraded app is a visible to-do.
- Moving from a Deployment needed one sync with pruning (`PRUNE=true scripts/argocd-sync.sh`), done in two steps so the Service never lost its endpoints.

---

## 19. A disposable EKS cluster, built to be cheap and to leave nothing behind

**Status:** written and validated (`terraform validate` in CI), not yet applied. It waits on an AWS account.

**Decision:** `infra/aws-eks/` creates a VPC, EKS and one node group with plain `aws_*` resources, and `scripts/eks-up.sh` installs the same platform on it with `KUBE_CONTEXT=platform-eks scripts/cluster-up.sh`. `scripts/eks-down.sh` destroys it and then lists anything still billing in the region, failing if it finds something.

**Why these choices:**
- **No NAT gateway:** it bills more per hour than the whole node group. Nodes sit in public subnets with public IPs, and their security group allows no inbound traffic from the internet.
- **Spot nodes by default** (two instance types, for more spot pools), with `ON_DEMAND` one variable away.
- **No load balancers or EBS volumes:** everything is reached with `kubectl port-forward` and Prometheus keeps data on `emptyDir`, so `terraform destroy` really removes everything.
- **The API endpoint only accepts the caller's current IP**, and access entries (not the `aws-auth` ConfigMap) make only the creator an admin.
- **`allowed_account_ids` in the provider:** Terraform refuses to touch any account but the one passed in, so a work profile on the same laptop can't be hit by mistake.
- **Plain resources, not the community EKS module:** every IAM role and policy is visible in about 160 lines, which is the point of a learning project. A team running many clusters would use the module.

**What it cost:** local Terraform state, acceptable only because the cluster lives for one session; anything long-lived needs an S3 backend with locking. The scripts are bash and assume the AWS CLI's `aws login` profile.

---

## What would change for a real production version of this

Being direct about the boundary between "portfolio demonstration" and "production-ready," since that's a fair question to be asked directly:

- **Multi-cluster / real cloud targets.** Everything here targets a single local `kind` cluster. Crossplane's case for provisioning real AWS resources (see decision #1) becomes strong again the moment this needs to manage actual cloud infrastructure.
- **Real secrets management.** See decision #11 — the current "exclude it from Git, trust Terraform state" approach is a workable demo pattern, not a production secrets story.
- **AI guardrail model choice.** Groq's free tier was the right call for a zero-cost portfolio project. A production deployment handling real infrastructure risk would reasonably weigh a frontier model's stronger reasoning against the real (if modest) per-call cost.
- **Automated ArgoCD sync**, once the pipeline has a track record — see decision #9.
- **Real backup/restore for the database template.** The current version has no backup mechanism at all; a `CronJob`-based `pg_dump` pattern was scoped out of v1 as an explicit, documented follow-up rather than left as a silent gap.
- **Encryption at rest for database storage.** `kind`'s default local storage provisioner doesn't support it — a real deployment on a cloud-backed storage class would need to verify and likely explicitly configure this, not assume it's on by default.

# Self-Service Infrastructure Platform

A portfolio project demonstrating a self-service infrastructure catalog:
developers request pre-approved, guardrailed environments through a
Backstage portal; Terraform provisions them; GitOps (ArgoCD) delivers
them; an AI layer watches for anomalies.

## Why this exists

Manual, ticket-driven infrastructure provisioning lets mistakes creep in
(over-permissioned roles, missing resource limits, config drift). This
platform makes the safe way to provision something the *only* way, by
encoding guardrails into templates rather than relying on someone
remembering a checklist.

## Repository structure

| Folder | Purpose |
|---|---|
| `terraform-golden-path/` | Phase 2: the original hand-written Terraform module (namespace + scoped RBAC + quota) — the reference implementation everything else was built to match. |
| `gitops-manifests/` | Source of truth ArgoCD watches. One subfolder per tenant, each containing clean, hand-verified Kubernetes YAML. |
| `argocd-apps/` | ArgoCD `Application` and `ApplicationSet` definitions that sync `gitops-manifests/` to the cluster. |
| `backstage-templates/` | The Backstage software template (`template.yaml` + Terraform skeleton) that developers use to self-serve new environments. |
| `backstage/` | The Backstage application itself — the self-service catalog UI and backend, including two custom scaffolder actions (`terraform:apply`, `terraform:export-manifests`) that bridge Backstage to Terraform and Kubernetes. |
| `docs/` | Architecture decisions and tradeoffs (Crossplane vs. Terraform, ArgoCD vs. manual deploys, etc.) |

## How a new environment gets created

1. A developer fills out the "New Microservice Environment" form in Backstage
   (tenant name, resource quota, which Kubernetes resources their
   ServiceAccount may read — read-only, from a fixed allow-list; secrets
   are never offered as an option).
2. Backstage renders a parameterized Terraform module and runs
   `terraform apply` against the cluster.
3. The resulting live resources are exported and cleaned into GitOps-ready
   YAML, committed to `gitops-manifests/<tenant>/` via a pull request.
4. Once merged, an ArgoCD `ApplicationSet` auto-discovers the new folder
   and syncs it — no per-tenant ArgoCD config is ever hand-written.

## Local-only, zero cost

Everything runs against a local `kind` cluster. No real AWS resources
are provisioned by this platform's templates.

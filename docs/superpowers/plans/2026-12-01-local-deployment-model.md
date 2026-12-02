# Plan: Local (self-hosted) deployment model

Status: APPROVED by the owner 2026-12-01. Scope: slices 0 to 3. L-2 OpenBao, L-4 Keycloak, L-5 path-filtered + nightly. Once approved, the implementing session commits it as
`docs/superpowers/plans/2026-12-01-local-deployment-model.md`.

## Goal

Make "local" a real **deployment target**, a self-hosted peer of AKS, not only the CI test harness (D-016, D-111). The
Developer Contract v1 should hold on infrastructure you own, with the same topology and the same proof points as the AKS
design: split control and workload clusters, Terraform-managed foundations, a cross-cluster secret broker, and an
identity provider. Cloud spend: $0.

## What exists today (verified 2026-12-01)

| Capability | Today on kind | Evidence |
|---|---|---|
| Clusters | One collapsed cluster with both capability labels (D-002) | `make kind-up` from zero in 15m41s; all Applications Synced and Healthy |
| CNI | OSS Cilium 1.20.4 (`byo` values), LB IPAM | network-contract suite passes |
| Git and GitOps | In-cluster Gitea + Argo CD (D-043) | j1 to j3 pass |
| Databases | CloudNativePG through the `local` composition (D-053) | j4 passes |
| App identity | `local` AppIdentity; issuers per workload group from EnvironmentConfig `local-platform` (D-104, D-109) | j5 passes |
| Secret broker | A `vault-<team>-<env>` namespace on the same cluster (D-064) | j4 passes |
| Foundations | `infra/kind/bootstrap.sh` (bash), not Terraform | — |
| Human identity | kubeconfig admin only; Entra groups exist only on AKS | — |
| Supply chain | GHCR + public Sigstore (contract v1) | doctor PROFILE=github |

`make e2e-all`: 8 of 8 suites pass in 18m18s on Docker Desktop/WSL2 with 31.2 GiB for the engine.

## Gaps this plan closes, and what it leaves out

| Gap | In scope | Why |
|---|---|---|
| Split topology is only proven on AKS (ADR-0001's split fitness check "doesn't run on kind") | **Yes, slice 1** | The core architecture claim; there's enough memory now |
| Cross-cluster secret broker (Key Vault's role) | **Yes, slice 1** | Split topology can't work without it |
| Terraform never applied | **Yes, slice 2** | IaC proof without cloud spend |
| Human SSO and group RBAC (Entra's role) | **Yes, slice 3** | Tenant RBAC by group, not only by ServiceAccount |
| Private registry and Sigstore | **No, deferred** | Changes `reusable-build-sign@v1` and D-026 admission (contract v1 surface): needs a major bump and an ADR |
| Persistent k3s or Talos on hardware | **No, deferred** | A new placement target once slices 1 to 3 pass; needs hardware |

## Slices (each is its own PR, approved separately, CLAUDE.md DoD)

### Slice 0: ADR and decisions (docs only)
- ADR-0015 "Local deployment target": options, the decision, and an AKS-native alternative per component (D-entries
  below). Update the README matrix and `docs/frameworks/` for the new components (broker, IdP).
- Exit: `make verify-docs` passes; the owner approves the ADR.

### Slice 1: Split topology on kind + secret broker
- `infra/kind`: `TOPOLOGY=collapsed|split` (default `collapsed`, so CI and the existing flow don't change).
  - Split: kind clusters `gp-control` and `gp-wl1` on the shared `kind` Docker network. Each has its own non-overlapping
    Cilium LB IPAM pool derived from the network (as D-068 does) and its own service-account issuer, so j5 checks a real
    cross-cluster issuer.
  - Cluster Secrets (D-023): control gets `hosts-control-plane`; wl1 gets `hosts-workloads` and
    `workload-group: shared`. Argo CD on control reaches wl1 with a bearer token for an `argocd-manager` ServiceAccount
    that has a scoped ClusterRole (the local stand-in for `argocd-k8s-auth azure`, D-085). The token is created at
    bootstrap and never written to Git.
  - EnvironmentConfig `local-platform` lists wl1's issuer for group `shared`.
- **Secret broker (decision L-2):** OpenBao on the control cluster, exposed to wl1 through an LB IP. Two ESO providers:
  the `vault` SecretStore (PushSecret writer, tenant namespace on control) and the `platform` SecretStore (ExternalSecret
  reader, app namespace on wl1), each with Kubernetes auth bound to one ServiceAccount per team and env. That keeps
  D-064's isolation: developers have no access, and a team can't read another team's path. The collapsed mode keeps D-064.
- Run ADR-0001's split fitness check on local split: no Crossplane CRDs, ProviderConfigs or credential Secrets on wl1.
- CI: collapsed stays the per-PR gate. Split runs on PRs that touch `infra/kind`, `platform/appsets`, `platform/bootstrap`
  or `platform/tenancy`, plus nightly (decision L-5). Measure memory first. The F49 peak is 5.97 GiB for one cluster; split
  is unmeasured, so confirm it fits the 16 GB public runner before gating on it.
- Exit: in split mode `make e2e-all` passes, including placement, the split fitness check and a cross-tenant OpenBao deny
  case. Collapsed mode still passes. Peak memory for split is measured and recorded as an F-entry, and the doctor
  threshold is updated.

### Slice 2: Terraform for local foundations (decision L-3)
- `infra/envs/local` mirroring `infra/envs/sandbox`: kind clusters (kind Terraform provider), plus Cilium, Gitea,
  Argo CD and cluster Secrets through the helm and kubernetes providers. Pinned and checksum-verified per D-048, with
  versions in `tools/versions.env`.
- `make local-up|local-plan|local-down` wraps `terraform -chdir=infra/envs/local`. `bootstrap.sh` stays for CI until
  parity is proven, then is retired or kept (a D-entry decides).
- Tag-equivalent labels (ADR-0007) on every Kubernetes object it creates.
- Exit: `terraform plan` shows no changes after `apply`. `apply` then `destroy` round-trips with no leftover Docker
  networks or containers (the local version of `aks-verify-teardown`). Both slice 1 suites pass on a Terraform-built
  platform. Run tflint and `terraform validate` in `make validate`.

### Slice 3: Local identity provider (decision L-4)
- Keycloak on the control cluster: a `golden-path` realm with users and groups declared in Git (realm import, no
  click-ops), standing in for Entra groups. The team files' group IDs get a `local` mapping. The kind API servers trust
  Keycloak as an OIDC issuer (kubeadm patches). Argo CD SSO uses Keycloak, and group-based AppProject and RBAC roles
  mirror AKS's Azure RBAC. Measure Keycloak's memory and bootstrap time and record them; they count against the runner
  budget.
- Extend the cross-tenant deny tests (D-025) to OIDC users: a team-a user is denied team-b at the Kubernetes API and in
  Argo CD.
- Exit: a new journey (doc in `docs/journeys/` and an e2e suite, per the invariant) passes in both topologies. No step
  needs `cluster-admin`.

## Decisions to log (D-numbers picked at commit time after the D-089 check)

| # | Decision | Recommended | Alternatives | AKS-native alternative |
|---|---|---|---|---|
| L-1 | Local is a deployment target with two topologies; collapsed stays the CI default | Yes | Split only (slower CI); collapsed only (status quo) | AKS control + workload (ADR-0001) |
| L-2 | Local secret broker for split | OpenBao (Vault API, ESO `vault` provider) | ESO `kubernetes` provider pointed at the control cluster API (no new component, but spoke credentials to the hub's API); keep D-064 namespaces (impossible across clusters) | Key Vault |
| L-3 | Local foundations in Terraform | kind + helm + kubernetes providers in `infra/envs/local` | Keep bash (no IaC proof); OpenTofu (D-088 already chose Terraform) | `infra/envs/sandbox` |
| L-4 | Local identity provider | **Keycloak (chosen by the owner)**: a full IdP with realms and groups, closer to Entra | Dex (lighter, static users, Argo CD's bundled broker; recommended in the draft for laptop and CI cost) | Microsoft Entra ID |
| L-5 | CI for split | Path-filtered PRs + nightly; collapsed on every PR | Split on every PR (CI time, runner memory) | Live AKS runs (D-087) |

## Risks
- **Runner memory:** split may not fit GitHub's public runner; measure before gating.
- **Kind on Windows** is unsupported upstream (F37); this repo tests it itself. Split adds cross-cluster networking on
  Docker Desktop (D-057 class of issues).
- **Third-party Terraform provider (kind):** community maintained. Pin and verify it, and record it as a supply-chain
  trust decision.
- **Images:** any new component (OpenBao, Dex) uses a Chainguard image if one is available on the free tier (latest +
  digest); verify before pinning, or log the exception.
- **Talking points:** update the private notes after each D-entry (CLAUDE.md).

## Suggested order and timing
Slice 0, then 1, 2, 3, each a PR with `make quick-check`, `make validate`, `make verify-docs`, `make e2e-all` (both
topologies from slice 1 on), `/code-review` and the `pr-reviewer` subagent. Shared resource: the `golden-path` kind
cluster belongs to one session at a time. Split uses new cluster names (`gp-control`, `gp-wl1`) so it doesn't collide.

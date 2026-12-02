# ADR-0015: Local deployment target

- **Status:** Proposed
- **Date:** 2026-12-01
- **Contract promise:** P1 A place to run · P2 An identity
- **CNCF capability domain(s):** Infrastructure services; Identity and secret services; Automation for delivering and verifying services
- **Related decisions:** D-002, D-016, D-023, D-043, D-064, D-085, D-088, D-111, D-112, D-113, D-114, D-115, D-116, D-117

## Context
Until now, "local" has meant the CI test harness: one collapsed kind cluster that carries both capability labels (D-002,
D-023), built by `infra/kind/bootstrap.sh` and used to prove each phase at zero cost before AKS (D-016, D-111). Three of
the AKS design's central claims can't be checked there:

- **The control/workload split (ADR-0001).** Its isolation check, "no Crossplane CRD, `ProviderConfig` or cloud-credential
  Secret on a workload-only cluster", is scoped to split AKS and "deliberately doesn't run on kind". D-002 collapsed kind to
  one cluster because two clusters didn't fit a laptop. On the owner's current workstation (Docker Desktop on WSL2, 31.2 GiB
  for the engine, 8 CPUs) the collapsed platform comes up from zero in 15m41s and `make e2e-all` passes 8 of 8 suites in
  18m18s (F75). That run didn't sample memory, so whether two clusters fit is still open. The F49 peak is 5.97 GiB for one cluster; a split peak is unmeasured.
- **A cross-cluster secret broker.** On AKS, Key Vault carries connection details from the control cluster's PushSecret to
  the workload cluster's ExternalSecret (ADR-0002). On kind, a `vault-<team>-<env>` namespace on the same cluster stands in
  for it (D-064). A namespace can't span two clusters.
- **Human identity.** On AKS, Entra ID groups drive Kubernetes and Argo CD RBAC. On kind, the only human is the kubeconfig
  admin, so cross-tenant deny (D-025) is proven for ServiceAccounts, not for people in groups.

Terraform is the engine for platform foundations (D-088, ADR-0009), but it has only been validated statically; it has never
been applied anywhere.

The owner approved a plan (`docs/superpowers/plans/2026-12-01-local-deployment-model.md`) that makes local a deployment target,
a self-hosted peer of AKS, in four slices: this decision record, then split topology with a secret broker, then Terraform for
local foundations, then a local identity provider. Each slice is a separate PR, approved separately. This ADR records the
decisions; the slices prove them.

## Decision drivers
- Prove the architecture's core claims (split, broker, group RBAC, IaC) on infrastructure the owner controls, at $0.
- Keep the Developer Contract v1 surface unchanged: no chart, XRD, workflow or policy-set change for developers.
- Keep the per-PR gate fast and inside the 16 GB public runner; split must not slow every PR until it's measured.
- Mirror AKS mechanisms, not just outcomes: capability-label placement (D-023), a hub that holds no stored spoke credential
  in Git, per-team/env secret isolation (D-064), group-based RBAC.
- Each local component names the AKS-native component it stands in for, so nothing local leaks into the AKS design.

## Options considered

### Topology (D-112)
| Option | Pros | Cons | Cost / operational load |
|---|---|---|---|
| **AKS-native:** split AKS control + workload clusters (ADR-0001) | The production design; Workload Identity, Key Vault, Entra | Costs money per hour; slow to iterate; no live run yet (Phase 4) | Azure charges for two clusters |
| Collapsed kind only (status quo, D-002) | Fast; fits the runner; proven by all suites | The split and its isolation check stay unproven until AKS | None new |
| Split kind only | Closest to AKS | Every PR pays for two clusters; runner memory unknown | Two clusters per run |
| **Two topologies: `collapsed` (default, per PR) and `split` (opt-in)** | CI unchanged; the split is proven locally | Two bootstrap paths to keep working | Split runs path-filtered and nightly (D-116) |

### Cross-cluster secret broker (D-113)
| Option | Pros | Cons | Cost / operational load |
|---|---|---|---|
| **AKS-native:** Azure Key Vault per team and env | Managed; Entra-authenticated; what AKS uses (ADR-0002) | Not available locally; needs Azure credentials from kind | Per-operation charges |
| **OpenBao on the control cluster, ESO `vault` provider** | Same ESO store names and the same PushSecret → store → ExternalSecret flow as Key Vault; Kubernetes auth binds a role to named ServiceAccounts in named namespaces and validates tokens with the TokenReview API, including from a remote cluster (F70); Linux Foundation (OpenSSF) project | A new stateful component; no Chainguard free-tier image (F73), so the upstream image is pinned by digest; the ESO provider supports the KV engine only (F70) | One StatefulSet on control |
| ESO `kubernetes` provider pointed at the control cluster's API | No new component | Each spoke holds credentials to the hub's Kubernetes API, the credential direction ADR-0001 exists to avoid | None |
| Keep D-064 namespaces | Already proven | Impossible across two clusters | — |

### Local foundations as code (D-114)
| Option | Pros | Cons | Cost / operational load |
|---|---|---|---|
| **AKS-native:** `infra/envs/sandbox` (Terraform, azurerm) | The production foundation | Applying it costs money | Azure charges |
| **Terraform: kind + helm + kubernetes providers in a local env** | The same engine as AKS (D-088); `plan`, `apply`, `destroy` are proven end to end at $0 | The kind provider is a community fork owned by an individual account (F74): a supply-chain trust decision; two bootstrap paths until parity | Pinned, checksum-locked providers (D-048) |
| Keep `bootstrap.sh` only | Proven; no new dependency | Terraform is never applied anywhere | None |
| OpenTofu | Open-source engine | D-088 already chose Terraform; two engines in one repo | Another pinned CLI |

### Local identity provider (D-115)
| Option | Pros | Cons | Cost / operational load |
|---|---|---|---|
| **AKS-native:** Microsoft Entra ID groups with Azure RBAC for Kubernetes and Argo CD SSO | The production IdP | Not available offline or at $0 for a reference repo | Entra tenant |
| **Keycloak (owner's choice)** | A full IdP with realms, users and groups, closer to Entra; a realm imports from a JSON file at startup, so it can be declared in Git (F71); CNCF Incubating (F71); Argo CD documents it as an OIDC provider with a `groups` claim and group RBAC (F71) | Another stateful component with its own database; memory and start-up time unmeasured until slice 3; no Chainguard free-tier image (F73) | One Deployment plus its database |
| Dex (recommended in the draft) | Argo CD already bundles it (F71); CNCF Sandbox (F71); the draft expected it to cost less on a laptop and in CI (not measured) | An OIDC identity service in front of upstream connectors; local users are static entries in its config or added through its gRPC API (F71) | No new image beyond Argo CD's |

The Kubernetes API servers trust the IdP through structured authentication configuration (`--authentication-config`), which
is stable since Kubernetes v1.34, takes several JWT issuers, and maps the username and groups claims (F72). The kind node
image is v1.37.

### CI for split (D-116)
| Option | Pros | Cons | Cost / operational load |
|---|---|---|---|
| **AKS-native:** live AKS runs (D-087) | The real platform | Cost and credentials; not per PR | Azure charges |
| **Path-filtered PRs + nightly; collapsed on every PR** | The PR gate keeps its time; changes that can break the split are tested before merge | A split regression from an unfiltered path is found up to a day later | One extra job on matching PRs, one nightly |
| Split on every PR | Every change tested both ways | Doubles e2e time per PR; may not fit the runner | Two clusters per PR |

## Decision
Local becomes a deployment target with two topologies, set by `TOPOLOGY=collapsed|split` (D-112). `collapsed` stays the
default and the per-PR gate. `split` builds `gp-control` and `gp-wl1`, places components by the same capability labels as AKS
(D-023), and lets Argo CD reach the spoke with a scoped `argocd-manager` bearer token created at bootstrap and never written to
Git. In split, OpenBao on the control cluster is the cross-cluster secret broker (D-113). Local foundations move to Terraform
in `infra/envs/local` (D-114). Keycloak is the local identity provider, chosen by the owner over Dex (D-115). Split runs in CI
on path-filtered PRs and nightly (D-116).

AKS-native alternative per component:

| Local component | Stands in for (AKS) | Promise |
|---|---|---|
| kind `split`: `gp-control` + `gp-wl1` | AKS Standard control + workload clusters (ADR-0001) | P1 |
| `argocd-manager` bearer token per spoke, created at bootstrap | `argocd-k8s-auth azure` with Workload Identity (D-085) | P1 |
| OpenBao, ESO `vault` provider, Kubernetes auth per team and env | Azure Key Vault per team and env (ADR-0002) | P2 |
| Terraform kind + helm + kubernetes providers | Terraform azurerm in `infra/envs/sandbox` (ADR-0009) | P1 |
| Keycloak realm, groups and API-server OIDC trust | Microsoft Entra ID groups, Azure RBAC, Argo CD SSO | P2 |

The Developer Contract v1 surface doesn't change: the same store names (`vault`, `platform`), chart values, XRDs and policies
work in both topologies. Out of scope: a private registry and Sigstore (that changes `reusable-build-sign@v1` and D-026
admission, so it needs a major contract bump), and persistent k3s or Talos on hardware (a later placement target).

## Consequences
- Positive: ADR-0001's isolation check, a cross-cluster broker, group-based cross-tenant deny and a Terraform apply/destroy
  round trip can all be proven on a workstation at $0, before any Azure spend.
- Positive: each local component maps to the AKS component it imitates, so a passing local suite is evidence for the
  mechanism, and the AKS run tests only what is Azure-specific.
- Negative / accepted trade-offs: two topologies and, until parity is proven, two bootstrap paths to maintain. OpenBao and
  Keycloak add two stateful components that use upstream images pinned by digest rather than Chainguard images (F73). The kind
  Terraform provider is community maintained (F74). Keycloak's memory and start-up time are unmeasured; slice 3 measures them and
  they count against the runner budget. Split may not fit the 16 GB public runner; it is measured before it gates.
- Negative: the bearer token for `argocd-manager` is a stored spoke credential on the hub (in a Secret, never in Git), which
  D-085 removed on AKS. It is scoped by a ClusterRole and exists only in local split.
- Negative: OpenBao's remote-cluster Kubernetes auth needs either a stored reviewer token from `gp-wl1` on the hub or
  `system:auth-delegator` for each client (F70). D-113 takes the second: each ESO ServiceAccount gets a ClusterRoleBinding
  that lets it create TokenReviews and SubjectAccessReviews on its own cluster, and the hub stores no second spoke credential.
- Escape hatch: `TOPOLOGY=collapsed` keeps today's single-cluster flow and D-064's namespace broker unchanged.

## Fitness check
Per slice; this ADR moves to **Accepted** only when all pass.
- **Slice 1 (split):** in `split`, `make e2e-all` passes, including placement against both cluster Secrets, ADR-0001's
  isolation check on `gp-wl1` (no Crossplane CRD, `ProviderConfig` or credential Secret), and a cross-tenant OpenBao deny case
  (team-a's ServiceAccount can't read team-b's path). `collapsed` still passes. Peak split memory is recorded as an F-entry.
- **Slice 2 (Terraform):** `terraform plan` shows no changes after `apply`; `apply` then `destroy` leaves no kind containers or
  Docker networks behind; the slice 1 suites pass on a Terraform-built platform; `make validate` runs `terraform validate` and
  tflint on the local env.
- **Slice 3 (Keycloak):** a new journey and its e2e suite pass in both topologies: a team-a user is denied team-b at the
  Kubernetes API and in Argo CD, and no step needs `cluster-admin`.

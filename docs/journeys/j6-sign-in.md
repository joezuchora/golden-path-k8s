# J6 Sign in with your team identity

**Who:** an app team developer. **Contract promise:** P3 (a way to see what it's doing, inside your team's scope) and the
cross-tenant deny every backend owes before developers use it (D-025). **Suite:** `make e2e JOURNEY=j6-sign-in`, in both
topologies (`TOPOLOGY=collapsed|split`).

## What the developer does

1. Signs in to the platform's identity provider. On AKS that's Microsoft Entra ID; locally it's Keycloak, with the
   `golden-path` realm, its users and groups declared in Git (`platform/components/keycloak/files/realm.json`, D-115).
2. Uses the ID token, and nothing else, with `kubectl` and the Argo CD API.

## What the platform guarantees

- The token carries the developer's team group, and each API server maps it: user `oidc:<name>`, group `team-a`. No
  token may claim a `system:` name or group (D-123).
- The team's existing grants apply unchanged: read access to its own app namespace on the workload cluster and its tenant
  namespace on the control cluster, and its own Argo CD project. Another team's namespaces, projects and apps are denied,
  and there are no cluster-scoped reads.
- No developer path needs `cluster-admin`: the developer can't create workloads or read Secrets directly; changes go through
  Git (J1).

## How the suite proves it

`tests/e2e/j6-sign-in/sign-in.sh` signs in as `dev-a` (team-a) and `dev-b` (team-b) with a password grant. The test users'
passwords are set by the bootstrap and kept in Secret `keycloak/keycloak-test-users`; they're never in Git. It calls the
Kubernetes API with only the bearer token (no client certificate), checks `auth whoami`, `auth can-i` and a real denied
request on both clusters, and calls the Argo CD API with the same token. The password grant is a test shortcut; people use the
browser flow (authorization code with PKCE) on the same client.

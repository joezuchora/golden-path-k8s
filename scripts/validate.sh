#!/usr/bin/env bash
# validate.sh: `make validate`, every static check (CLAUDE.md "Commands"). Offline except for schema downloads.
#   schemas      kubeconform on every rendered chart (CRD schemas from a pinned CRDs-catalog commit)
#   helm         helm lint on every chart
#   crossplane   crossplane resource validate (XRDs + compositions) and composition render golden files (D-040)
#   invariants   CLAUDE.md invariants that a lint can prove
#   terraform    terraform fmt, init (no backend) + validate per env root, provider lock coverage, tag lint, tflint
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$ROOT/.bin:$PATH"
cd "$ROOT"
while IFS='=' read -r k val; do [[ $k =~ ^[A-Z0-9_]+$ ]] && { [ -n "${!k:-}" ] || printf -v "$k" '%s' "$val"; }; done <tools/versions.env
CRDS_CATALOG="${CRDS_CATALOG:-c86448cbf1a840ca62d119259864863897c8748a}"   # datreeio/CRDs-catalog, 2026-11-05 (D-039 age rule)
K8S_SCHEMA_VERSION="${K8S_SCHEMA_VERSION:-1.37.0}"   # = the kind node image (tools/versions.env)
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; skips=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; fails=$((fails+1)); }
# REQUIRE_ALL=1 (CI) turns every SKIP into a FAIL, so a required check can't pass by not running (D-069).
skip() { if [ "${REQUIRE_ALL:-0}" = 1 ]; then fail "required but skipped: $*"; else printf 'SKIP  %s\n' "$*"; skips=$((skips+1)); fi; }
hdr()  { printf '\n== %s\n' "$*"; }

render_all() { # name → rendered file, for every chart the platform ships, per profile
  local c p
  for c in platform/components/*/; do
    c="${c%/}"; [ -f "$c/Chart.yaml" ] || continue
    for p in kind managed byo; do
      local vf=(-f "$c/values.yaml"); [ -f "$c/values.yaml" ] || vf=()
      [ -f "$c/values-$p.yaml" ] && vf+=(-f "$c/values-$p.yaml")
      [ "$p" != kind ] && vf+=(-f scripts/ci/platform-values-aks.yaml)   # the AKS cluster Secret's platform-values (D-081)
      if ! helm template "$(basename "$c")" "$c" "${vf[@]}" >"$W/comp-$(basename "$c")-$p.yaml" 2>"$W/err"; then
        rm -f "$W/comp-$(basename "$c")-$p.yaml"
        if [ "$p" = kind ] || [ -f "$c/values-$p.yaml" ]; then fail "render $c ($p): $(head -3 "$W/err")"
        else printf 'INFO  %s: no %s profile yet (no values-%s.yaml, Phase 4): %s\n' "$c" "$p" "$p" "$(head -1 "$W/err" | cut -c1-120)"; fi
      fi
    done
  done
  # Components guarded by controlPlaneOnly (D-078) render nothing above; render their split-AKS mode too.
  for c in $(grep -l 'condition: global.platform.controlPlaneOnly' platform/components/*/Chart.yaml | xargs -n1 dirname); do
    helm template "$(basename "$c")" "$c" -f "$c/values.yaml" --set global.platform.controlPlaneOnly=true \
      >"$W/comp-$(basename "$c")-control-plane-only.yaml" 2>"$W/err" || fail "render $c (controlPlaneOnly): $(head -3 "$W/err")"
  done
  for t in platform/tenancy/teams/*.yaml; do
    for cap in control-plane workloads; do
      helm template t platform/tenancy/chart -f platform/tenancy/chart/values.yaml -f platform/tenancy/chart/values-kind.yaml \
        -f platform/policies/verified-bases.yaml -f "$t" --set capability=$cap \
        --set global.platform.gitBase=http://gitea-http.gitea.svc:3000 \
        --set global.platform.platformRepo=http://gitea-http.gitea.svc:3000/x/y.git >"$W/tenancy-$(basename "$t" .yaml)-$cap.yaml" 2>"$W/err" \
        || fail "render tenancy $t ($cap): $(head -3 "$W/err")"
      # AKS profile (D-078, D-080, D-081): keyvault backend and GitHub deploy repos, with test identities for every env. The
      # provider client ID names its tenant, so the ProviderConfig check below can tell one tenant's from another's (D-099).
      yq -o json '{"azure": {"tenantId": "00000000-0000-0000-0000-000000000000", "subscriptionId": "00000000-0000-0000-0000-000000000000",
          "tenants": ([.envs[] as $e | {"key": (.team + "-" + $e), "value": {"keyVaultUrl": "https://kv-test.vault.azure.net/",
           "writerClientId": "11111111-1111-1111-1111-111111111111", "readerClientId": "22222222-2222-2222-2222-222222222222",
           "providerClientId": ("provider-" + .team + "-" + $e)}}] | from_entries)}}' "$t" >"$W/tv.json"
      helm template t platform/tenancy/chart -f platform/tenancy/chart/values.yaml -f platform/tenancy/chart/values-managed.yaml \
        -f platform/policies/verified-bases.yaml -f "$t" -f "$W/tv.json" --set capability=$cap \
        --set global.platform.gitBase=https://github.com --set-string 'global.platform.deployRepoTemplate=joezuchora/gp-{team}-deploy' \
        --set global.platform.platformRepo=https://github.com/x/y.git >"$W/tenancy-$(basename "$t" .yaml)-$cap-managed.yaml" 2>"$W/err" \
        || fail "render tenancy $t ($cap, managed): $(head -3 "$W/err")"
      # Split kind (D-113): the openbao backend, with the cluster Secrets' tenancy-values that infra/kind/bootstrap.sh writes.
      printf 'secrets:
  backend: openbao
  openbao: {server: "http://openbao.openbao.svc:8200", authMount: %s, readerMounts: [kubernetes-gp-wl1]}
'         "$([ $cap = control-plane ] && echo kubernetes || echo kubernetes-gp-wl1)" >"$W/tv-openbao.values"
      helm template t platform/tenancy/chart -f platform/tenancy/chart/values.yaml -f platform/tenancy/chart/values-kind.yaml \
        -f platform/policies/verified-bases.yaml -f "$t" -f "$W/tv-openbao.values" --set capability=$cap \
        --set global.platform.gitBase=http://gitea-http.gitea.svc:3000 \
        --set global.platform.platformRepo=http://gitea-http.gitea.svc:3000/x/y.git >"$W/tenancy-$(basename "$t" .yaml)-$cap-openbao.yaml" 2>"$W/err" \
        || fail "render tenancy $t ($cap, openbao): $(head -3 "$W/err")"
    done
  done
  for p in kind managed byo; do
    helm template hello charts/golden-service -n team-a-dev -f charts/golden-service/values-$p.yaml \
      -f charts/golden-service/ci/full-values.yaml >"$W/gs-$p.yaml" 2>"$W/err" || fail "render golden-service ($p): $(head -3 "$W/err")"
  done
  # Split kind (D-121): golden-service with the workload cluster's pinned cidr egress, and OpenBao enabled with a spoke (D-113).
  printf 'platform: {dependencyEgress: cidr, dependencyCIDRs: [172.18.255.192/27]}\n' >"$W/gs-split.values"
  helm template hello charts/golden-service -n team-a-dev -f charts/golden-service/values-kind.yaml \
    -f charts/golden-service/ci/full-values.yaml -f "$W/gs-split.values" >"$W/gs-split.yaml" 2>"$W/err" || fail "render golden-service (split): $(head -3 "$W/err")"
  helm template openbao platform/components/openbao -n openbao -f platform/components/openbao/values.yaml \
    --set openbao.enabled=true --set openbao.loadBalancerIP=172.18.255.210 --set 'openbao.spokes[0].name=gp-wl1' \
    --set 'openbao.spokes[0].host=https://172.18.0.3:6443' --set 'openbao.spokes[0].caCert=test' \
    >"$W/comp-openbao-split.yaml" 2>"$W/err" || fail "render openbao (enabled): $(head -3 "$W/err")"
  helm template keycloak platform/components/keycloak -n keycloak -f platform/components/keycloak/values.yaml     --set keycloak.enabled=true --set keycloak.loadBalancerIP=172.18.255.211     >"$W/comp-keycloak-enabled.yaml" 2>"$W/err" || fail "render keycloak (enabled): $(head -3 "$W/err")"
}

hdr "chart dependencies"
for c in platform/components/*/; do
  c="${c%/}"; [ "$(yq '.dependencies // [] | length' "$c/Chart.yaml" 2>/dev/null)" = 0 ] && continue
  [ -f "$c/Chart.yaml" ] || continue
  if [ ! -d "$c/charts" ]; then
    helm dependency update "$c" >"$W/dep" 2>&1 && pass "fetched $c dependencies (pinned in Chart.yaml)" || fail "helm dependency update $c: $(tail -2 "$W/dep")"
  fi
done
git diff --quiet -- 'platform/components/*/Chart.lock' && pass "every Chart.lock unchanged by the fetch" || fail "a Chart.lock changed: $(git diff --stat -- 'platform/components/*/Chart.lock' | tail -1)"

hdr "helm lint"
for c in charts/golden-service platform/tenancy/chart platform/components/*/; do
  c="${c%/}"; [ -f "$c/Chart.yaml" ] || continue
  args=(); [ -f "$c/values-kind.yaml" ] && args+=(-f "$c/values-kind.yaml")
  case "$c" in
    charts/golden-service) args+=(-f charts/golden-service/ci/full-values.yaml --namespace team-a-dev) ;;
    platform/tenancy/chart) args+=(-f platform/tenancy/teams/team-a.yaml --set capability=workloads) ;;
  esac
  if out="$(helm lint "$c" "${args[@]}" 2>&1)"; then pass "helm lint $c"; else fail "helm lint $c: $(echo "$out" | grep -E 'ERROR|Error' | head -3)"; fi
done

hdr "render"
render_all
pass "rendered $(ls "$W" | grep -c '\.yaml$') manifests (components × profiles, tenancy × teams × capabilities, golden-service × modes)"

hdr "schemas (kubeconform, Kubernetes $K8S_SCHEMA_VERSION + CRDs-catalog@${CRDS_CATALOG:0:7})"
if out="$(kubeconform -strict -summary -kubernetes-version "$K8S_SCHEMA_VERSION" -schema-location default \
     -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/$CRDS_CATALOG/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
     -ignore-missing-schemas "$W"/*.yaml platform/appsets/*.yaml $(ls platform/bootstrap/*.yaml | grep -v values) 2>&1)"; then
  pass "kubeconform: $(echo "$out" | tail -1)"
  echo "INFO  kubeconform 'Skipped' counts objects whose CRD has no schema in the pinned catalog; those objects are not schema-validated"
else fail "kubeconform:"; echo "$out" | grep -vE '^$' | tail -15 | sed 's/^/        /'; fi

hdr "crossplane (D-040)"
xp=platform/components/crossplane-config
S="$W/xp-schemas"; mkdir -p "$S"
helm template xp "$xp" -f "$xp/values-kind.yaml" --show-only templates/platform.yaml | yq 'select(.kind == "CompositeResourceDefinition")' >"$S/xrds.yaml"
for c in cloudnative-pg external-secrets; do
  helm template x "platform/components/$c" --include-crds -f "platform/components/$c/values.yaml" 2>/dev/null | yq 'select(.kind == "CustomResourceDefinition")' >"$S/crds-$c.yaml"
done
helm template xp "$xp" -f "$xp/values-managed.yaml" -f scripts/ci/platform-values-aks.yaml --show-only templates/platform.yaml | yq 'select(.kind == "Provider")' >"$S/providers.yaml"
# Every XRD (one composition file per profile, named after it) has both compositions and both render tests.
for x in $(ls "$xp"/compositions/*/*.yaml | xargs -n1 basename | sed 's/\.yaml$//' | sort -u); do
  for prov in local azure; do
    [ -f "$xp/compositions/$prov/$x.yaml" ] || fail "XRD $x has no $prov composition (CLAUDE.md: every XRD needs azure and local)"
    [ -f "$xp/render-tests/$x/$prov/expected.yaml" ] || fail "XRD $x has no render test render-tests/$x/$prov/expected.yaml"
  done
done
# render-tests/<xrd>/<case>/: the case's profile is its name up to the first "-". A case with expected-error.txt must
# fail to render, with that text in the error (a guard that keeps composed resources on missing inputs, D-104).
if docker info >/dev/null 2>&1; then
  for g in "$xp"/render-tests/*/*/; do
    g="${g%/}"; c="$(basename "$g")"; x="$(basename "$(dirname "$g")")"; prov="${c%%-*}"; t="$x/$c"
    render=(crossplane composition render "$g/xr.yaml" "$xp/compositions/$prov/$x.yaml" "$xp/render-tests/functions.yaml"
            --required-resources "$g/required.yaml")
    [ -f "$g/observed.yaml" ] && render+=(--observed-resources "$g/observed.yaml")
    if [ -f "$g/expected-error.txt" ]; then
      want="$(tr -d '\r' <"$g/expected-error.txt")"
      if "${render[@]}" >/dev/null 2>"$W/err"; then fail "composition render ($t) succeeded; it must fail with: $want"
      elif grep -qF "$want" "$W/err"; then pass "composition render ($t) fails as expected ($want)"
      else fail "composition render ($t) failed with another error: $(tail -2 "$W/err")"; fi
      continue
    fi
    if ! "${render[@]}" >"$W/render-$x-$c.yaml" 2>"$W/err"; then fail "composition render ($t): $(tail -3 "$W/err")"; continue; fi
    if diff -u "$g/expected.yaml" "$W/render-$x-$c.yaml" >"$W/diff"; then pass "composition render ($t) matches render-tests/$t/expected.yaml"
    else fail "composition render ($t) differs from its golden file:"; head -30 "$W/diff" | sed 's/^/        /'; fi
    if out="$(crossplane resource validate "$S" "$W/render-$x-$c.yaml" 2>&1)"; then pass "crossplane resource validate ($t): $(echo "$out" | tail -1)"
    else fail "crossplane resource validate ($t):"; echo "$out" | grep -E '^\[x\]|error' | head -10 | sed 's/^/        /'; fi
  done
else skip "crossplane composition render and resource validate need Docker (F26): not run"; fi

hdr "invariants (CLAUDE.md)"
# Database egress is the platform's choice, not the team's (D-121): split renders a CIDR rule; a team values file asking for
# cidr to 0.0.0.0/0 loses to the cluster Secret's pinned golden-service-values (applied last, like Argo CD's `values`); cidr
# without CIDRs fails to render.
gsbase=(-n team-a-dev -f charts/golden-service/values-kind.yaml -f charts/golden-service/ci/full-values.yaml)
if grep -q 'toCIDR: \["172.18.255.192/27"\]' "$W/gs-split.yaml"; then pass "golden-service split: database egress is the pinned CIDR (D-121)"
else fail "golden-service split: no toCIDR rule for the pinned range"; fi
printf 'platform: {dependencyEgress: cidr, dependencyCIDRs: [0.0.0.0/0]}\n' >"$W/gs-team.values"
yq -r '.metadata.annotations["platform.example.org/golden-service-values"]' platform/bootstrap/cluster-kind.yaml >"$W/gs-pin.values"
if helm template hello charts/golden-service "${gsbase[@]}" -f "$W/gs-team.values" -f "$W/gs-pin.values" 2>/dev/null | grep -q toCIDR; then
  fail "a team values file can open cidr egress past the kind cluster Secret's pin (D-121)"
else pass "a team's cidr egress is overridden by the cluster Secret's pinned golden-service-values (D-121)"; fi
if helm template hello charts/golden-service "${gsbase[@]}" --set platform.dependencyEgress=cidr >/dev/null 2>&1; then
  fail "golden-service renders cidr egress without dependencyCIDRs"
else pass "golden-service refuses cidr egress without dependencyCIDRs"; fi
# The OpenBao sweep keeps young mounts and refuses an empty namespace list (D-119).
if grep -q 'created" \] && \[ $((now - created)) -lt 120 ]' "$W/comp-openbao-split.yaml" && grep -q 'refusing to sweep' "$W/comp-openbao-split.yaml"; then
  pass "openbao sweep: 120 s grace period and empty-list guard rendered (D-119)"
else fail "openbao sweep is missing its grace period or empty-list guard"; fi
# Kyverno policy set v1 is CEL-only (D-042).
if grep -rlE '^kind: (ClusterPolicy|Policy)$' platform charts >/dev/null 2>&1; then fail "ClusterPolicy/Policy found: $(grep -rlE '^kind: (ClusterPolicy|Policy)$' platform charts | tr '\n' ' ')"
else pass "no ClusterPolicy/Policy (D-042)"; fi
# Placement: exactly one capability file per component (D-023).
for c in platform/components/*/; do
  n="$(ls "$c" | grep -cE '^(control-plane|workloads|bootstrap)\.yaml$')"
  [ "$n" = 1 ] || fail "$c has $n placement files (need exactly one of control-plane.yaml, workloads.yaml, bootstrap.yaml)"
done; pass "every component has exactly one placement file (D-023)"
# ApplicationSets select clusters on exactly one capability label, never a name (D-023). The only other selector key is the
# workload group, and only next to hosts-workloads (D-079). Checked on the rendered ApplicationSets.
plbad=0
for f in platform/appsets/*.yaml "$W"/tenancy-*.yaml; do
  out="$(yq -o json -I0 'select(.kind == "ApplicationSet") | .. | select(tag == "!!map") | select(has("clusters")) | .clusters.selector' "$f" 2>/dev/null \
    | jq -r --arg f "$(basename "$f")" '(.matchLabels // {} | keys) as $k
        | ($k | map(select(startswith("platform.example.org/hosts-"))) | length) as $cap
        | if ((.matchExpressions // []) | length) > 0 then "\($f): matchExpressions in a cluster selector"
          elif $cap != 1 then "\($f): selects on \($k) (need exactly one capability label)"
          elif ($k - ["platform.example.org/hosts-control-plane", "platform.example.org/hosts-workloads", "platform.example.org/workload-group"] | length) > 0 then "\($f): selects on \($k) (only a capability label and the workload group)"
          elif ($k | index("platform.example.org/workload-group")) != null and ($k | index("platform.example.org/hosts-workloads")) == null then "\($f): workload-group without hosts-workloads"
          else empty end')"
  [ -z "$out" ] || { fail "$out"; plbad=1; }
done
[ $plbad = 0 ] && pass "ApplicationSets select on one capability label (+ the workload group for team apps) (D-023, D-079)"
# Team app Applications are unique per cluster (D-079): the name carries the cluster's name.
for f in "$W"/tenancy-*-control-plane.yaml "$W"/tenancy-*-control-plane-managed.yaml; do
  n="$(yq -r 'select(.kind == "ApplicationSet" and (.metadata.name | test("^apps-"))) | .spec.template.metadata.name' "$f")"
  case "$n" in *'{{ .name }}'*) ;; *) fail "$(basename "$f"): team app name '$n' has no cluster component (D-079)" ;; esac
done; pass "team app Application names include the cluster (D-079)"
# Component chart dependency versions equal tools/versions.env (D-039).
declare -A want=([cert-manager]=$CERT_MANAGER_CHART_VERSION [kyverno]=$KYVERNO_CHART_VERSION [external-secrets]=$ESO_CHART_VERSION \
  [external-secrets-push]=$ESO_CHART_VERSION [kyverno-control-plane]=$KYVERNO_CHART_VERSION [openbao]=$OPENBAO_CHART_VERSION \
  [reloader]=$RELOADER_CHART_VERSION [crossplane]=$CROSSPLANE_CHART_VERSION [cloudnative-pg]=$CNPG_CHART_VERSION)
for c in "${!want[@]}"; do
  got="$(yq '.dependencies[0].version' "platform/components/$c/Chart.yaml")"
  [ "$got" = "${want[$c]}" ] && pass "$c chart $got = versions.env" || fail "$c chart $got != versions.env ${want[$c]}"
done
# OpenBao (D-113): the server image and the tenancy chart's configuration Jobs use one digest-pinned ref, at versions.env.
obs="$(yq '.openbao.server.image.tag' platform/components/openbao/values.yaml)"; obj="$(yq '.secrets.openbao.image' platform/tenancy/chart/values.yaml)"
if [[ ! $obs =~ ^$OPENBAO_VERSION@sha256:[0-9a-f]{64}$ ]]; then fail "openbao server image tag '$obs' is not $OPENBAO_VERSION@sha256:<digest> (versions.env)"
elif [ "$obj" != "quay.io/openbao/openbao:$obs" ]; then fail "tenancy secrets.openbao.image '$obj' != the server image quay.io/openbao/openbao:$obs"
else pass "OpenBao $OPENBAO_VERSION digest-pinned; server and configuration Jobs agree"; fi
# Composition functions: the cluster install and the render tests use one ref, <versions.env version>@sha256:<digest> (D-093).
CPC=platform/components/crossplane-config
for fn in "goTemplating function-go-templating $FUNCTION_GO_TEMPLATING_VERSION" "autoReady function-auto-ready $FUNCTION_AUTO_READY_VERSION"; do
  read -r key name ver <<<"$fn"
  ref="$(yq ".functions.$key" "$CPC/values.yaml")"
  rt="$(yq "select(.metadata.name == \"$name\") | .spec.package" "$CPC/render-tests/functions.yaml")"
  if [[ ! $ref =~ ^xpkg\.crossplane\.io/crossplane-contrib/$name:$ver@sha256:[0-9a-f]{64}$ ]]; then
    fail "$CPC/values.yaml functions.$key '$ref' is not $name:$ver@sha256:<digest> (versions.env, D-093)"
  elif [ "$rt" != "$ref" ]; then fail "$name: render-tests/functions.yaml '$rt' != values.yaml '$ref' (D-093)"
  else pass "$name $ver digest-pinned; install and render tests agree"; fi
done
# Tenant-scoped provider credentials (D-099, ADR-0013). A ClusterProviderConfig is reachable from any namespace (F63), so
# none may exist anywhere; each tenant namespace gets one ProviderConfig "tenant" with its own tenant's identity, and every
# azure managed resource names it.
cpcs="$(cat "$W"/*.yaml "$CPC"/render-tests/*/*/expected.yaml | yq -N 'select(.kind == "ClusterProviderConfig") | .metadata.name' 2>/dev/null | grep -v '^---' || true)"
[ -z "$cpcs" ] && pass "no ClusterProviderConfig in any render (D-099)" || fail "ClusterProviderConfig rendered: $cpcs (D-099: use the tenant's namespaced ProviderConfig)"
pcbad=0
for f in "$W"/tenancy-*-control-plane-managed.yaml; do
  team="$(basename "$f" -control-plane-managed.yaml)"; team="${team#tenancy-}"
  want="$(yq -r '.envs[] | "tenant-'"$team"'-" + . + " provider-'"$team"'-" + . + " tenant"' "platform/tenancy/teams/$team.yaml" | sort)"
  got="$(yq -N 'select(.kind == "ProviderConfig") | .metadata.namespace + " " + .spec.clientID + " " + .metadata.name' "$f" | sort)"
  [ "$got" = "$want" ] || { fail "$(basename "$f"): ProviderConfigs '$got', want one 'tenant' per tenant namespace with its own identity: '$want'"; pcbad=1; }
done
[ $pcbad = 0 ] && pass "each tenant namespace has one ProviderConfig 'tenant' with its own provider identity (D-099)"
mrbad="$(yq -N 'select(.apiVersion | test("\.upbound\.io/")) | select(.spec.providerConfigRef.kind != "ProviderConfig" or .spec.providerConfigRef.name != "tenant") | .kind + "/" + .metadata.name' "$CPC"/render-tests/*/azure/expected.yaml)"
n="$(yq -N 'select(.apiVersion | test("\.upbound\.io/")) | .kind' "$CPC"/render-tests/*/azure/expected.yaml | grep -c . || true)"
[ -z "$mrbad" ] && [ "${n:-0}" -gt 0 ] && pass "azure composition: all $n managed resources use ProviderConfig/tenant (D-099)" \
  || fail "azure composition managed resources not on ProviderConfig/tenant: ${mrbad:-none rendered}"
# Every provider's service account is federated to every tenant's provider identity: the two lists must match.
provs="$(yq -r '.azure.providers[]' "$CPC/values.yaml" | sed -E 's#.*/##; s#:.*##' | sort | tr '\n' ' ')"
tfsas="$(tr -d '\r' <infra/envs/sandbox/variables.tf | sed -n '/variable "crossplane_provider_service_accounts"/,/^}/p' | sed -n 's/.*default *= *\[\(.*\)\].*/\1/p' | tr -d '" ' | tr ',' '\n' | sort | tr '\n' ' ')"
[ "$provs" = "$tfsas" ] && pass "Crossplane providers = federated provider service accounts ($provs)" \
  || fail "crossplane-config providers ($provs) != infra/envs/sandbox crossplane_provider_service_accounts ($tfsas): a provider without a federated credential can't authenticate (D-099)"
# Images: Chainguard bases only, digest-pinned (CLAUDE.md "Images").
for d in apps/*/Dockerfile; do
  bad="$(grep -E '^ARG (BUILDER|BASE)_IMAGE=' "$d" | grep -vE '=cgr\.dev/chainguard/[a-z0-9-]+:latest(-dev)?@sha256:[0-9a-f]{64}$' || true)"
  froms="$(grep -E '^FROM ' "$d" | grep -vE '^FROM \$\{(BUILDER|BASE)_IMAGE\}' || true)"
  [ -z "$bad$froms" ] && pass "$d: Chainguard :latest@sha256 bases only" || fail "$d: non-Chainguard or unpinned base: $bad $froms"
done
# Every image a chart renders is digest-pinned.
unpinned="$(cat "$W"/gs-*.yaml "$W"/tenancy-*.yaml | yq -N '.. | select(has("image")) | .image' 2>/dev/null | grep -v '@sha256:' | sort -u || true)"
[ -z "$unpinned" ] && pass "golden-service and tenancy render only digest-pinned images" || fail "unpinned images: $unpinned"
# golden-service renders identically in cilium_mode managed and byo (CLAUDE.md "cilium_mode").
if diff -q "$W/gs-managed.yaml" "$W/gs-byo.yaml" >/dev/null; then pass "golden-service: managed and byo renders are identical"
else fail "golden-service renders differ between managed and byo:"; diff "$W/gs-managed.yaml" "$W/gs-byo.yaml" | head -10; fi
# No tag / cost-center fields in the app surface (D-017).
if yq '.properties | keys | .[]' charts/golden-service/values.schema.json | grep -qiE '^(team|owner|cost.?center|costCenter|tags|labels)$'; then
  fail "golden-service schema exposes an ownership/tag field (D-017)"
else pass "golden-service schema has no team/owner/cost-center/tags fields (D-017)"; fi
if [ -s "$S/xrds.yaml" ]; then
  if yq "$S/xrds.yaml" | yq '.. | select(has("properties")) | .properties | keys | .[]' | grep -qiE '^(team|owner|costCenter|cost-center|tags)$'; then
    fail "an XRD schema exposes an ownership/tag field (D-017)"; else pass "XRD schemas have no team/owner/cost-center/tags fields (D-017)"; fi
fi
# GitHub Actions: every `uses:` of a remote action is pinned to a commit SHA; cosign checksum matches the lock.
bad="$(grep -hE '^\s*(- )?uses: ' .github/workflows/*.yaml | grep -vE 'uses: \./' | grep -vE '@[0-9a-f]{40}( |$)' || true)"
[ -z "$bad" ] && pass "every GitHub Action is pinned by commit SHA" || fail "actions not pinned by SHA: $bad"
# Workflows parse as YAML (GitHub rejects the whole file otherwise, and the checks below would silently see nothing).
for f in .github/workflows/*.yaml; do
  yq -e '.jobs' "$f" >/dev/null 2>"$W/err" && pass "$f parses" || fail "$f isn't valid YAML: $(head -1 "$W/err")"
  # A comma inside an unquoted flow-mapping value splits it into a stray null key, which GitHub's schema rejects.
  nulls="$(yq -o json '.' "$f" | jq -r 'paths(type == "null") | map(tostring) | join(".")')"
  [ -z "$nulls" ] || fail "$f has null values (stray keys from an unquoted comma?): $nulls"
done
# Workflows: no ${{ }} expression inside a run: script; values reach the shell through env: (D-069, GitHub script injection).
inj="$(for f in .github/workflows/*.yaml; do yq -r '.jobs[].steps[]? | select(.run != null) | .run' "$f" | grep -n '\${{' | sed "s|^|$f: |"; done || true)"
[ -z "$inj" ] && pass "no \${{ }} expressions inside workflow run: scripts (D-069)" || { fail "workflow scripts expand expressions directly (use env:):"; echo "$inj" | head -10 | sed 's/^/        /'; }
lock="$(awk -v v="$COSIGN_VERSION" '$1=="cosign" && $2==v && $3=="linux-amd64" {print $5}' tools/checksums.lock)"
wf="$(sed -n 's/^\s*COSIGN_SHA256: \([0-9a-f]*\).*/\1/p' .github/workflows/reusable-build-sign.yaml)"
[ -n "$lock" ] && [ "$lock" = "$wf" ] && pass "reusable-build-sign cosign checksum = tools/checksums.lock" || fail "cosign checksum in the workflow ($wf) != lock ($lock)"
# Repo coordinates appear only as rendered by render-repo-coords.sh (D-046).
if out="$(bash scripts/render-repo-coords.sh --check 2>&1)"; then pass "${out#PASS: }"; else fail "$out"; fi
# Every journey has an e2e suite (CLAUDE.md "journeys").
for j in docs/journeys/*.md; do
  [ -e "$j" ] || continue; [ "$(basename "$j")" = README.md ] && continue
  id="$(basename "$j" .md)"; [ -d "tests/e2e/$id" ] || fail "journey $id has no tests/e2e/$id"
done; pass "every docs/journeys page has a tests/e2e suite"

hdr "Argo CD notifications (D-043, D-067)"
# Argo CD parses each template and trigger as YAML before rendering it, so a YAML error silently disables every
# notification. Parse them the same way.
nbad=0
for key in $(yq -r '.notifications.templates // {} | keys | .[]' platform/bootstrap/argocd-values.yaml) $(yq -r '.notifications.triggers // {} | keys | .[]' platform/bootstrap/argocd-values.yaml); do
  sect=templates; case "$key" in trigger.*) sect=triggers ;; esac
  if ! yq -r ".notifications.$sect[\"$key\"]" platform/bootstrap/argocd-values.yaml | yq -e '.' >/dev/null 2>"$W/err"; then
    fail "notification $key isn't valid YAML: $(head -2 "$W/err")"; nbad=1
  fi
done
[ $nbad = 0 ] && pass "every Argo CD notification template and trigger parses as YAML"

hdr "terraform (D-083, D-088)"
# Static only: init without a backend downloads the pinned providers; nothing here talks to Azure.
if compgen -G "infra/envs/*/*.tf" >/dev/null; then
  terraform fmt -recursive -check infra >"$W/fmt" 2>&1 && pass "terraform fmt" || fail "terraform fmt: $(head -5 "$W/fmt" | tr '\n' ' ')"
  for e in infra/envs/*/; do
    e="${e%/}"
    if ! terraform -chdir="$e" init -backend=false -input=false -lockfile=readonly >"$W/init" 2>&1; then
      fail "terraform init $e (readonly lock): $(grep -iE 'error' "$W/init" | head -2)"; continue
    fi
    terraform -chdir="$e" validate -no-color >"$W/tv" 2>&1 && pass "terraform validate $e" || fail "terraform validate $e: $(grep -A3 -i error "$W/tv" | head -6 | tr '\n' ' ')"
    # The committed lock covers every platform tools/install.sh supports, so no contributor's init rewrites it.
    nh="$(grep -c '"h1:' "$e/.terraform.lock.hcl" || true)"
    [ "${nh:-0}" -ge 10 ] && pass "$e/.terraform.lock.hcl has $nh h1 hashes (5 platforms × providers)" || fail "$e/.terraform.lock.hcl has ${nh:-0} h1 hashes; run: terraform -chdir=$e providers lock -platform=linux_amd64 -platform=linux_arm64 -platform=darwin_amd64 -platform=darwin_arm64 -platform=windows_amd64"
    # ADR-0007: every azurerm resource whose type supports tags sets tags (the provider schema decides what's taggable).
    # Only roots that use azurerm; infra/envs/local (kind) is checked for Kubernetes labels below (D-114).
    grep -q 'hashicorp/azurerm' "$e/versions.tf" || continue
    terraform -chdir="$e" providers schema -json 2>/dev/null \
      | jq -r '.provider_schemas | to_entries[] | select(.key | endswith("/azurerm")) | .value.resource_schemas | to_entries[]
               | select(.value.block.attributes.tags != null) | .key' | tr -d '\r' | sort -u >>"$W/taggable"
    [ -s "$W/taggable" ] || { fail "couldn't read the azurerm schema for the tag check ($e)"; continue; }
  done
  # ADR-0007 for infra/envs/local (D-114): every Kubernetes object Terraform creates carries the platform labels.
  unlabelled="$(awk '
      FNR == 1 { t = "" }
      t == "" && match($0, /^resource "kubernetes_[a-z0-9_]+" "[^"]+"/) { split($0, a, "\""); t = a[2] "." a[4]; has = 0; depth = 0; start = FNR }
      t != "" {
        line = $0; sub(/#.*/, "", line)
        if (line ~ /platform_labels/) has = 1
        o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
        if (depth == 0 && (o + c) > 0) { if (!has) print t " (" FILENAME ":" start ")"; t = "" }
      }' infra/envs/local/*.tf)"
  # The team label marks a tenant namespace for admission and the gateway; platform objects must not carry it (D-122).
  if awk '/platform_labels = \{/,/^  \}/' infra/envs/local/main.tf | grep -q 'platform.example.org/team'; then
    fail "infra/envs/local platform_labels carry platform.example.org/team, which makes platform namespaces tenant namespaces (D-122)"
  else pass "infra/envs/local platform labels carry no team label (D-122)"; fi
  [ -z "$unlabelled" ] && pass "every Kubernetes object infra/envs/local creates carries the platform labels (ADR-0007)" \
    || fail "Kubernetes objects without the platform labels (ADR-0007): $unlabelled"
  untagged="$(find infra -name '*.tf' -not -path '*/.terraform/*' -print0 | xargs -0 awk '
      FNR == 1 { depth = 0; t = "" }
      t == "" && match($0, /^resource "[a-z0-9_]+" "[^"]+"/) { split($0, a, "\""); t = a[2]; n = a[4]; depth = 0; has = 0; start = FNR }
      t != "" {
        line = $0; sub(/#.*/, "", line)
        if (depth == 1 && line ~ /^[ \t]*tags[ \t]*=/) has = 1
        o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
        if (depth == 0 && FNR >= start && (o + c) > 0) { print t, n, FILENAME ":" start, has; t = "" }
      }' | while read -r t n where has; do
        grep -qx "$t" "$W/taggable" && [ "$has" = 0 ] && echo "$t.$n ($where)"; done || true)"
  [ -z "$untagged" ] && pass "every taggable azurerm resource sets tags (ADR-0007)" || fail "taggable resources without tags (ADR-0007): $untagged"
  tflint --recursive --chdir infra >"$W/tflint" 2>&1 && pass "tflint" || fail "tflint: $(grep -E 'Warning|Error' "$W/tflint" | head -3 | tr '\n' ' ')"
else fail "no Terraform root under infra/envs/ (Phase 4 ships infra/envs/sandbox)"; fi

printf '\nvalidate: %d failed, %d skipped\n' "$fails" "$skips"
[ "$fails" -eq 0 ]

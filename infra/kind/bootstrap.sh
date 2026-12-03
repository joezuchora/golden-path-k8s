#!/usr/bin/env bash
# bootstrap.sh: create the kind platform and install what must exist before GitOps can run (D-016).
# Everything after Argo CD is reconciled from Git; this script only lays the foundation.
#
# Two topologies (D-112, ADR-0015), chosen with TOPOLOGY:
#   collapsed (default, the per-PR gate): one cluster, golden-path, that hosts both capabilities (D-002).
#   split: gp-control (hosts-control-plane: Argo CD hub, Gitea, Crossplane, OpenBao) and gp-wl1 (hosts-workloads, group
#          shared). Argo CD reaches gp-wl1 with an argocd-manager bearer token created here and never written to Git.
# Stages: preflight → clusters → gateway-api CRDs → cilium → gitea → argo → git seed → cluster Secrets → root app → converge.
# Usage: TOPOLOGY=collapsed|split bash infra/kind/bootstrap.sh up|down|preflight|sync-git
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export PATH="$ROOT/.bin:$PATH"
while IFS='=' read -r k val; do
  [[ $k =~ ^[A-Z0-9_]+$ ]] || continue
  [ -n "${!k:-}" ] || printf -v "$k" '%s' "$val"
done <"$ROOT/tools/versions.env"

TOPOLOGY="${TOPOLOGY:-collapsed}"
case "$TOPOLOGY" in
  collapsed) CONTROL=golden-path; WORKLOADS=golden-path; CLUSTERS=(golden-path); MIN_DEFAULT=8 ;;   # measured peak 5.97 GiB (F49)
  # Split runs two clusters: working set up to 8.4 GiB, every suite passes on the 16 GB runner (F77, D-116).
  split) CONTROL=gp-control; WORKLOADS=gp-wl1; CLUSTERS=(gp-control gp-wl1); MIN_DEFAULT=12 ;;
  *) echo "TOPOLOGY must be collapsed or split (got '$TOPOLOGY')"; exit 2 ;;
esac
MIN_MEM_GIB="${MIN_MEM_GIB:-$MIN_DEFAULT}"
CTX="kind-$CONTROL"
k() { kubectl --context "$CTX" "$@"; }                 # the control cluster (the only cluster when collapsed)
kw() { kubectl --context "kind-$WORKLOADS" "$@"; }     # the workload cluster (the same cluster when collapsed)
kc() { local c=$1; shift; kubectl --context "kind-$c" "$@"; }
step() { printf '\n==> %s\n' "$*"; }

preflight() {
  step "preflight ($TOPOLOGY)"
  command -v docker >/dev/null || { echo "FAIL: docker CLI not found"; exit 1; }
  docker info >/dev/null 2>&1 || { echo "FAIL: Docker engine not reachable. Start Docker Desktop (or the engine) and retry."; exit 1; }
  local mem cg
  mem="$(docker info --format '{{.MemTotal}}')"; cg="$(docker info --format '{{.CgroupVersion}}')"
  local gib; gib="$(awk -v m="$mem" 'BEGIN{printf "%.1f", m/1073741824}')"
  echo "Docker: $(docker info --format '{{.ServerVersion}}'), memory ${gib} GiB, CPUs $(docker info --format '{{.NCPU}}'), cgroup v$cg"
  awk -v g="$gib" -v min="$MIN_MEM_GIB" 'BEGIN{exit !(g+0 >= min+0)}' \
    || { echo "FAIL: Docker has ${gib} GiB; the $TOPOLOGY kind platform needs at least ${MIN_MEM_GIB} GiB. Raise the Docker/WSL memory limit."; exit 1; }
  [ "$cg" = "2" ] || { echo "FAIL: cgroup v$cg; Cilium's socket-LB on kind needs cgroup v2 (F30)."; exit 1; }
  for t in kind kubectl helm jq; do command -v "$t" >/dev/null || { echo "FAIL: $t missing; run 'make tools'"; exit 1; }; done
  echo "PASS preflight"
}

config_of() { [ "$TOPOLOGY" = collapsed ] && echo "$ROOT/infra/kind/cluster.yaml" || echo "$ROOT/infra/kind/cluster-$1.yaml"; }

cluster() {
  local c
  for c in "${CLUSTERS[@]}"; do
    step "kind cluster $c ($KIND_NODE_IMAGE)"
    if kind get clusters 2>/dev/null | grep -qx "$c"; then
      echo "exists; exporting its kubeconfig context kind-$c"
      kind export kubeconfig --name "$c"
    else
      kind create cluster --config "$(config_of "$c")" --image "$KIND_NODE_IMAGE" --wait 0s
    fi
  done
}

gateway_api() {
  local c
  for c in "${CLUSTERS[@]}"; do
    step "Gateway API CRDs $GATEWAY_API_VERSION (standard channel) on $c"
    kc "$c" apply --server-side -f "https://github.com/kubernetes-sigs/gateway-api/releases/download/$GATEWAY_API_VERSION/standard-install.yaml"
  done
}

cilium() {
  local c extra=()
  # Split: each cluster announces its own LoadBalancer IPs on the shared kind network (L2 announcements), so gp-wl1 can
  # reach a control-cluster service such as OpenBao (D-113). Collapsed keeps today's in-cluster-only LB IPs.
  [ "$TOPOLOGY" = split ] && extra=(--set l2announcements.enabled=true --set externalIPs.enabled=true
    --set k8sClientRateLimit.qps=20 --set k8sClientRateLimit.burst=40)
  for c in "${CLUSTERS[@]}"; do
    step "Cilium $CILIUM_CHART_VERSION on $c"
    helm --kube-context "kind-$c" upgrade --install cilium oci://quay.io/cilium/charts/cilium --version "$CILIUM_CHART_VERSION" \
      --namespace kube-system \
      -f "$ROOT/platform/components/cilium/values.yaml" -f "$ROOT/platform/components/cilium/values-kind.yaml" \
      --set k8sServiceHost="$c-control-plane" "${extra[@]}" --wait --timeout 10m
    kc "$c" -n kube-system rollout status ds/cilium --timeout=5m
    kc "$c" wait --for=condition=Ready nodes --all --timeout=5m
    lb_pool "$c"
  done
}

kind_prefix() {
  local sub; sub="$(docker network inspect kind --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9.]+/16$' | head -1)"
  [ -n "$sub" ] || { echo "FAIL: the kind network has no IPv4 /16 subnet ($(docker network inspect kind --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}')); see docs/getting-started.md (subnet clashes)" >&2; exit 1; }
  echo "$sub" | cut -d. -f1-2
}

lb_pool() {
  # Gateway LoadBalancer IPs come from the top of the kind Docker network. Docker picks that network's subnet when kind
  # first creates it (F37), so the pool is derived from the real subnet rather than assumed. In split, the clusters get
  # non-overlapping halves of the range, because they share the network.
  local c=$1 prefix lo=200 hi=250
  prefix="$(kind_prefix)"
  case "$TOPOLOGY/$c" in split/gp-control) hi=223 ;; split/gp-wl1) lo=224 ;; esac   # control fits one /27 (D-121)
  echo "kind network $prefix.0.0/16 → $c LoadBalancer pool $prefix.255.$lo-$prefix.255.$hi"
  # The Cilium operator registers its CRDs shortly after the agents roll out; wait for them (the Terraform path gets here
  # right after helm returns, D-122).
  local crd
  for crd in ciliumloadbalancerippools.cilium.io ciliuml2announcementpolicies.cilium.io; do
    for _ in $(seq 1 60); do kc "$c" get crd "$crd" >/dev/null 2>&1 && break; sleep 5; done
    kc "$c" wait --for condition=Established "crd/$crd" --timeout=120s >/dev/null
  done
  if [ "$c" = "$CONTROL" ]; then
    # .210 (OpenBao) and .211 (Keycloak's issuer) are fixed platform addresses: their own pool, drawn from only by Services
    # labelled platform.example.org/fixed-ip, so no gateway or database endpoint can take them first (D-123).
    sed -e "s/172\.18\./$prefix./g" -e "s/255\.200$/255.$lo/" -e "s/255\.250$/255.$hi/" \
        -e "s/^    - start: $prefix\.255\.$lo$/    - start: $prefix.255.$lo\n      stop: $prefix.255.209\n    - start: $prefix.255.212/" \
        "$ROOT/platform/components/cilium/lb-pool-kind.yaml" | kc "$c" apply -f -
    kc "$c" apply -f - <<EOF
apiVersion: cilium.io/v2
kind: CiliumLoadBalancerIPPool
metadata: {name: kind-platform-fixed}
spec:
  blocks: [{start: $prefix.255.210, stop: $prefix.255.211}]
  serviceSelector: {matchLabels: {platform.example.org/fixed-ip: "true"}}
EOF
  else
    sed -e "s/172\.18\./$prefix./g" -e "s/255\.200$/255.$lo/" -e "s/255\.250$/255.$hi/" "$ROOT/platform/components/cilium/lb-pool-kind.yaml" | kc "$c" apply -f -
  fi
  [ "$TOPOLOGY" = split ] && kc "$c" apply -f "$ROOT/platform/components/cilium/l2-policy-kind.yaml"
  return 0
}

converge() {
  # kind-up returns a platform, not a promise: wait until the root app has rendered every ApplicationSet's Applications
  # and all of them are Synced and Healthy. Without this, a suite run first on a fresh cluster races the tenancy render
  # (O1 saw no RoleBindings yet, D-077). Each capability is on exactly one cluster in both topologies, so the count is the same.
  step "wait for the platform to converge (every Argo CD Application Synced and Healthy)"
  local want=0 n bad deadline=$((SECONDS + ${CONVERGE_TIMEOUT:-900}))
  want=$(( $(ls "$ROOT"/platform/components/*/control-plane.yaml "$ROOT"/platform/components/*/workloads.yaml | wc -l) \
           + 2 * $(ls "$ROOT"/platform/tenancy/teams/*.yaml | wc -l) ))
  while :; do
    n="$(k -n argocd get applications -l platform.example.org/capability -o name 2>/dev/null | wc -l | tr -d ' ')"
    bad="$(k -n argocd get applications -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{"\n"}{end}' 2>/dev/null \
      | grep -v '=Synced/Healthy$' || true)"
    if [ "$n" -ge "$want" ] && [ -z "$bad" ]; then echo "converged: $n platform Applications Synced/Healthy"; return 0; fi
    if [ $SECONDS -ge $deadline ]; then
      echo "FAIL: not converged after ${CONVERGE_TIMEOUT:-900}s ($n of $want platform Applications rendered). Not yet Synced/Healthy:"
      echo "${bad:-none}" | sed 's/^/  /'; return 1
    fi
    sleep 10
  done
}

gitea() {
  step "Gitea $GITEA_CHART_VERSION (kind Git host, D-043) on $CONTROL"
  k create namespace gitea --dry-run=client -o yaml | k apply -f - >/dev/null
  if ! k -n gitea get secret gitea-admin >/dev/null 2>&1; then
    k -n gitea create secret generic gitea-admin --from-literal=username=gitea_admin       --from-literal=password="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)Aa1!" >/dev/null
  fi
  helm --kube-context "$CTX" upgrade --install gitea gitea --repo https://dl.gitea.com/charts/ --version "$GITEA_CHART_VERSION"     --namespace gitea -f "$ROOT/platform/bootstrap/gitea-values-kind.yaml" --wait --timeout 10m
}

argocd() {
  step "Argo CD chart $ARGOCD_CHART_VERSION on $CONTROL"
  # SSO with Keycloak (D-123): the issuer, client and local CA come from kc_pki, which runs first. Split: the hub's application
  # controller caches both clusters' resources and was OOM-killed at 1 GiB (D-119).
  local extra=(); [ "$TOPOLOGY" = split ] && extra=(--set controller.resources.limits.memory=2Gi)
  helm --kube-context "$CTX" upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm --version "$ARGOCD_CHART_VERSION"     --namespace argocd --create-namespace -f "$ROOT/platform/bootstrap/argocd-values.yaml" -f "$ROOT/platform/bootstrap/argocd-values-kind.yaml"     -f "$(kc_argocd)" "${extra[@]}" --wait --timeout 10m
}

seed_git() {
  step "seed Gitea (platform snapshot, team deploy repos, notification bot)"
  # shellcheck disable=SC1091
  . "$ROOT/infra/kind/gitea.sh"
  gitea_open; seed; gitea_close
}

# split_secrets: the two cluster Secrets of the split topology (D-023), with the per-environment values that aren't in Git
# (D-081): where OpenBao is and how each cluster authenticates to it (D-113), and the workload cluster's issuer (D-104).
split_secrets() {
  step "split: OpenBao's static seal key (D-113), generated here and kept only in Secret openbao/openbao-unseal on gp-control"
  k create namespace openbao --dry-run=client -o yaml | k apply -f - >/dev/null
  if ! k -n openbao get secret openbao-unseal >/dev/null 2>&1; then
    # Written with umask 077 and removed at once; the key exists only in the Secret afterwards.
    (umask 077; head -c 32 /dev/urandom >"$ROOT/.kube/openbao-unseal.$$")
    k -n openbao create secret generic openbao-unseal --from-file=key="$ROOT/.kube/openbao-unseal.$$" >/dev/null
    rm -f "$ROOT/.kube/openbao-unseal.$$"
  fi
  step "split: argocd-manager on gp-wl1 (a scoped ClusterRole and a token that never leaves the clusters)"
  kw apply -f "$ROOT/infra/kind/argocd-manager.yaml" >/dev/null
  local tok="" ca ip prefix bao issuer
  for _ in $(seq 1 30); do tok="$(kw -n kube-system get secret argocd-manager-token -o jsonpath='{.data.token}' 2>/dev/null | base64 -d)"; [ -n "$tok" ] && break; sleep 2; done
  [ -n "$tok" ] || { echo "FAIL: no token for kube-system/argocd-manager on gp-wl1"; exit 1; }
  ca="$(kw -n kube-system get secret argocd-manager-token -o jsonpath='{.data.ca\.crt}')"
  ip="$(docker inspect gp-wl1-control-plane --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')"
  prefix="$(kind_prefix)"; bao="http://$prefix.255.210:8200"   # OpenBao's LoadBalancer IP, requested from gp-control's pool
  issuer="$(MSYS_NO_PATHCONV=1 kw get --raw /.well-known/openid-configuration | jq -r .issuer)"
  echo "gp-wl1 API https://$ip:6443, issuer $issuer; OpenBao at $bao"
  local common platform_values
  common='{"platform.example.org/profile":"kind","platform.example.org/platform-repo":"http://gitea-http.gitea.svc:3000/joezuchora/golden-path-k8s.git","platform.example.org/platform-revision":"main","platform.example.org/git-base":"http://gitea-http.gitea.svc:3000"}'
  platform_values="$(jq -cn --arg kc "$(kc_ip)" --arg ip "$prefix.255.210" --arg host "https://$ip:6443" --arg ca "$(base64 -d <<<"$ca")" --arg iss "$issuer" '{
    openbao: {enabled: true, loadBalancerIP: $ip, spokes: [{name: "gp-wl1", host: $host, caCert: $ca}]},
    local: {issuers: [{cluster: "gp-wl1", issuer: $iss}], databaseExposure: "loadBalancer"},
    keycloak: {enabled: true, loadBalancerIP: $kc}}')"
  jq -n --argjson a "$common" --arg pv "$platform_values" --arg tv "$(printf 'secrets:\n  backend: openbao\n  openbao: {server: "http://openbao.openbao.svc:8200", authMount: kubernetes, readerMounts: [kubernetes-gp-wl1]}\n')" '{
    apiVersion: "v1", kind: "Secret", type: "Opaque",
    metadata: {name: "cluster-gp-control", namespace: "argocd",
      labels: {"argocd.argoproj.io/secret-type": "cluster", "platform.example.org/hosts-control-plane": "true"},
      annotations: ($a + {"platform.example.org/platform-values": $pv, "platform.example.org/tenancy-values": $tv})},
    stringData: {name: "gp-control", server: "https://kubernetes.default.svc", config: "{\"tlsClientConfig\":{\"insecure\":false}}"}}' | k apply -f -
  jq -n --argjson a "$common" --arg tv "$(printf 'secrets:\n  backend: openbao\n  openbao: {server: "%s", authMount: kubernetes-gp-wl1}\n' "$bao")" \
     --arg gs "$(jq -cn --arg c "$prefix.255.192/27" '{platform: {dependencyEgress: "cidr", dependencyCIDRs: [$c]}}')"      --arg host "https://$ip:6443" --arg cfg "$(TOK="$tok" jq -cn --arg ca "$ca" '{bearerToken: env.TOK, tlsClientConfig: {insecure: false, caData: $ca}}')" '{
    apiVersion: "v1", kind: "Secret", type: "Opaque",
    metadata: {name: "cluster-gp-wl1", namespace: "argocd",
      labels: {"argocd.argoproj.io/secret-type": "cluster", "platform.example.org/hosts-workloads": "true",
               "platform.example.org/workload-group": "shared"},
      annotations: ($a + {"platform.example.org/tenancy-values": $tv, "platform.example.org/golden-service-values": $gs})},
    stringData: {name: "gp-wl1", server: $host, config: $cfg}}' | k apply -f - >/dev/null
  echo "cluster Secrets: gp-control (hosts-control-plane), gp-wl1 (hosts-workloads, group shared)"
}

gitops() {
  step "GitOps: platform project, cluster Secrets (capability labels, D-023), root app"
  k apply -f "$ROOT/platform/bootstrap/project-platform.yaml"
  if [ "$TOPOLOGY" = split ]; then split_secrets; else
    k apply -f "$ROOT/platform/bootstrap/cluster-kind.yaml"
    # Per-environment values that aren't in Git (D-081): where Keycloak's issuer is (D-123).
    k -n argocd annotate secret cluster-in-cluster --overwrite \
      "platform.example.org/platform-values=$(jq -cn --arg kc "$(kc_ip)" '{keycloak: {enabled: true, loadBalancerIP: $kc}}')" >/dev/null
  fi
  k apply -f "$ROOT/platform/bootstrap/root-kind.yaml"
}

# shellcheck disable=SC1091
. "$ROOT/infra/kind/keycloak.sh"

case "${1:-up}" in
  preflight) preflight ;;
  # kc_wire restarts the API servers, so it runs before anything runs in the clusters, even Cilium (D-123).
  up) preflight; cluster; gateway_api; kc_pki; kc_wire; cilium; gitea; argocd; seed_git; gitops; converge
      step "kind-up done ($TOPOLOGY: the platform has converged; Argo CD reconciles it from Gitea)"
      for c in "${CLUSTERS[@]}"; do kc "$c" get nodes -o wide; done ;;
  # Steps that infra/envs/local (Terraform, D-114, D-122) runs after it has created the clusters, Cilium, Gitea, Argo CD and
  # the cluster Secrets: what needs CRDs that exist only at runtime, Git content, or a wait.
  # Terraform made the clusters: only export their kubeconfig (never fall through to kind create), then the CRDs.
  tf-gateway-crds) for c in "${CLUSTERS[@]}"; do kind export kubeconfig --name "$c" || { echo "FAIL: no kind cluster $c (Terraform should have created it)"; exit 1; }; done
                   gateway_api ;;
  tf-lb-pools) for c in "${CLUSTERS[@]}"; do lb_pool "$c"; done ;;
  tf-gitops) seed_git; k apply -f "$ROOT/platform/bootstrap/project-platform.yaml" -f "$ROOT/platform/bootstrap/root-kind.yaml" ;;
  converge) converge ;;
  tf-keycloak-pki) kc_pki ;;
  tf-keycloak-wire) kc_wire ;;
  sync-git) kc_pki; argocd; seed_git; gitops ;;   # after a local change: re-apply Argo CD's bootstrap-owned values and the cluster Secrets, push the tracked tree to Gitea
  down) # A Terraform-built platform (make local-up, D-122) is torn down by make local-down, so its state stays true.
    st="$ROOT/infra/envs/local/terraform.tfstate.d/$TOPOLOGY/terraform.tfstate"
    if [ -f "$st" ] && grep -q '"kind_cluster"' "$st"; then echo "FAIL: this $TOPOLOGY platform was built by Terraform; use make local-down TOPOLOGY=$TOPOLOGY"; exit 1; fi
    for c in "${CLUSTERS[@]}"; do kind delete cluster --name "$c"; done ;;
  *) echo "usage: TOPOLOGY=collapsed|split $0 up|down|preflight|sync-git|tf-gateway-crds|tf-lb-pools|tf-gitops|converge|tf-keycloak-pki|tf-keycloak-wire"; exit 2 ;;
esac

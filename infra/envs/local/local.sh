#!/usr/bin/env bash
# local.sh: the only way to apply, plan and destroy infra/envs/local (D-114, D-122), as infra/aks/aks.sh is for AKS.
#   up     preflight, terraform apply, then prove `terraform plan` shows no changes (exit criterion)
#   plan   terraform plan -detailed-exitcode (0 = no changes, 2 = changes)
#   down   terraform destroy, then prove no kind container of this topology is left (the local verify-teardown)
# TOPOLOGY=collapsed|split picks the clusters; each topology has its own Terraform workspace and local state (gitignored).
# Usage: TOPOLOGY=collapsed|split bash infra/envs/local/local.sh up|plan|down
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
export PATH="$ROOT/.bin:$PATH"
while IFS='=' read -r k val; do [[ $k =~ ^[A-Z0-9_]+$ ]] && { [ -n "${!k:-}" ] || printf -v "$k" '%s' "$val"; }; done <"$ROOT/tools/versions.env"
TOPOLOGY="${TOPOLOGY:-collapsed}"
case "$TOPOLOGY" in
  collapsed) CLUSTERS=(golden-path); KCFG="$ROOT/.kube/golden-path.yaml" ;;
  split) CLUSTERS=(gp-control gp-wl1); KCFG="$ROOT/.kube/gp-split.yaml" ;;
  *) echo "TOPOLOGY must be collapsed or split"; exit 2 ;;
esac
mkdir -p "$ROOT/.kube"
export TOPOLOGY TF_VAR_topology="$TOPOLOGY" TF_VAR_kubeconfig_path="$KCFG" TF_VAR_kind_node_image="$KIND_NODE_IMAGE" \
  TF_VAR_cilium_chart_version="$CILIUM_CHART_VERSION" TF_VAR_gitea_chart_version="$GITEA_CHART_VERSION" \
  TF_VAR_argocd_chart_version="$ARGOCD_CHART_VERSION"
tf() { terraform -chdir="$ROOT/infra/envs/local" "$@"; }
init() {
  tf init -input=false -lockfile=readonly >/dev/null
  tf workspace select -or-create "$TOPOLOGY" >/dev/null
}
plan_clean() { # exit criterion: after apply, the plan shows no changes
  local rc=0; tf plan -input=false -detailed-exitcode -no-color >"$ROOT/.kube/local-plan.txt" 2>&1 || rc=$?
  case $rc in
    0) echo "PASS terraform plan after apply: no changes ($TOPOLOGY)" ;;
    2) echo "FAIL terraform plan after apply shows changes ($TOPOLOGY):"; grep -E '^\s+[~+-]|will be|must be' "$ROOT/.kube/local-plan.txt" | head -30; return 1 ;;
    *) echo "FAIL terraform plan errored:"; tail -20 "$ROOT/.kube/local-plan.txt"; return 1 ;;
  esac
}
leftovers() { # the local verify-teardown: no container of this topology's kind clusters remains
  local c left=""
  for c in "${CLUSTERS[@]}"; do left+="$(docker ps -a --filter "label=io.x-k8s.kind.cluster=$c" --format '{{.Names}} ')"; done
  if [ -z "$left" ]; then echo "PASS no kind containers left for ${CLUSTERS[*]}"
  else echo "FAIL left behind: $left"; return 1; fi
  # The kind Docker network is shared by every kind cluster on the engine and created by kind, not by Terraform; report it.
  if docker network inspect kind >/dev/null 2>&1; then
    echo "INFO the shared kind network remains ($(docker ps -q --filter label=io.x-k8s.kind.role | wc -l | tr -d ' ') kind containers of other clusters on it)"
  fi
}
case "${1:-}" in
  up) TOPOLOGY="$TOPOLOGY" bash "$ROOT/infra/kind/bootstrap.sh" preflight; init
      tf apply -input=false -auto-approve
      plan_clean ;;
  plan) init; plan_clean ;;
  down) init
    # Deleting a cluster deletes everything in it. Destroying in-cluster objects one by one would wait on Argo CD finalizers
    # after Argo CD itself is gone, so they leave the state first and the destroy deletes only the clusters.
    for r in $(tf state list 2>/dev/null | grep -E '^(helm_release|kubernetes_)' || true); do tf state rm "$r" >/dev/null; done
    tf destroy -input=false -auto-approve; leftovers ;;
  *) echo "usage: TOPOLOGY=collapsed|split $0 up|plan|down"; exit 2 ;;
esac

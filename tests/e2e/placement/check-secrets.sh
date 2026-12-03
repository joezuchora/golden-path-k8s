#!/usr/bin/env bash
# Every cluster is a declarative Argo CD cluster Secret with independent capability labels (D-023). Collapsed: one Secret,
# in-cluster, with both capabilities and the "shared" workload group. Split (D-112): gp-control with only hosts-control-plane,
# and gp-wl1 with only hosts-workloads and group "shared"; the workload cluster's credential is a bearer token in the Secret,
# never a file in Git.
set -euo pipefail
. ../lib/topology.sh
jq() { command jq "$@" | tr -d '\r'; }   # the Windows jq build ends lines with CRLF
fail=0
# The placement contract (D-023): the secret type, the capability labels and the workload group. Ownership labels (ADR-0007,
# a Terraform-built platform adds them, D-122) aren't part of it.
labels() { kc -n argocd get secret "$1" -o json | jq -c '.metadata.labels | with_entries(select(.key | startswith("platform.example.org/hosts-") or . == "platform.example.org/workload-group" or . == "argocd.argoproj.io/secret-type"))'; }
expect() { # secret want-labels-json
  local got; got="$(labels "$1" 2>/dev/null || echo missing)"
  if [ "$(jq -S . <<<"$got" 2>/dev/null)" = "$(jq -S . <<<"$2")" ]; then echo "PASS $1 labels: $got"; else echo "FAIL $1 labels: $got (want $2)"; fail=1; fi
}
if is_split; then
  expect cluster-gp-control '{"argocd.argoproj.io/secret-type":"cluster","platform.example.org/hosts-control-plane":"true"}'
  expect cluster-gp-wl1 '{"argocd.argoproj.io/secret-type":"cluster","platform.example.org/hosts-workloads":"true","platform.example.org/workload-group":"shared"}'
  n="$(kc -n argocd get secrets -l argocd.argoproj.io/secret-type=cluster -o name | wc -l | tr -d ' ')"
  [ "$n" = 2 ] && echo "PASS exactly two cluster Secrets" || { echo "FAIL $n cluster Secrets (want 2)"; fail=1; }
  auth="$(kc -n argocd get secret cluster-gp-wl1 -o jsonpath='{.data.config}' | base64 -d | jq -r 'if .bearerToken then "bearer" else "none" end')"
  [ "$auth" = bearer ] && echo "PASS the hub reaches gp-wl1 with a bearer token held in the cluster Secret" || { echo "FAIL gp-wl1 auth: $auth"; fail=1; }
  can="$(kw auth can-i impersonate users --as system:serviceaccount:kube-system:argocd-manager 2>/dev/null || true)"
  [ "$can" = no ] && echo "PASS argocd-manager can't impersonate (scoped ClusterRole, not cluster-admin)" || { echo "FAIL argocd-manager can impersonate"; fail=1; }
else
  expect cluster-in-cluster '{"argocd.argoproj.io/secret-type":"cluster","platform.example.org/hosts-control-plane":"true","platform.example.org/hosts-workloads":"true","platform.example.org/workload-group":"shared"}'
fi
exit $fail

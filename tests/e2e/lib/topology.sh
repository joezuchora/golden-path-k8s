#!/usr/bin/env bash
# Which cluster an e2e step talks to (D-112, ADR-0015). The control cluster holds Argo CD, Gitea, the tenant namespaces and
# their XRs; the workload cluster holds the app namespaces, the gateway and admission. In the collapsed topology both are the
# one kind cluster. The Makefile exports the contexts and the workload cluster's Argo CD name (TOPOLOGY=collapsed|split).
# Source it; safe to source more than once.
# Chainsaw runs each script with its own temporary KUBECONFIG that holds only the test's cluster, so the named contexts come
# from the platform kubeconfig the Makefile exports as GP_KUBECONFIG (default: whatever KUBECONFIG says).
GP_KUBECONFIG="${GP_KUBECONFIG:-${KUBECONFIG:-$HOME/.kube/config}}"
GP_CTX_CONTROL="${GP_CTX_CONTROL:-$(kubectl --kubeconfig "$GP_KUBECONFIG" config current-context)}"
GP_CTX_WORKLOADS="${GP_CTX_WORKLOADS:-$GP_CTX_CONTROL}"
GP_WL_CLUSTER="${GP_WL_CLUSTER:-in-cluster}"   # the workload cluster's name in Argo CD: team app Applications end with it (D-079)
kc() { kubectl --kubeconfig "$GP_KUBECONFIG" --context "$GP_CTX_CONTROL" "$@"; }
kw() { kubectl --kubeconfig "$GP_KUBECONFIG" --context "$GP_CTX_WORKLOADS" "$@"; }
is_split() { [ "$GP_CTX_CONTROL" != "$GP_CTX_WORKLOADS" ]; }
# wl_kubeconfig <file>: a kubeconfig whose current context is the workload cluster, for tools that use the current context
# (scripts/idp-diagnose.sh, as a developer runs it against the cluster their app is on).
wl_kubeconfig() { (umask 077; kubectl --kubeconfig "$GP_KUBECONFIG" config view --raw >"$1") && kubectl --kubeconfig "$1" config use-context "$GP_CTX_WORKLOADS" >/dev/null; }

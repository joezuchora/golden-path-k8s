#!/usr/bin/env bash
# ADR-0001's split isolation check, run locally on the split topology (D-112): the cluster that has hosts-workloads without
# hosts-control-plane holds no Crossplane CRD, no ProviderConfig, no Crossplane or composed-database installation, no Argo CD
# cluster credential and no secret-broker key. Positive controls: the same probes find those things on the control cluster,
# so an empty answer means "absent", not "the probe is broken". The collapsed topology co-locates by design and skips.
set -euo pipefail
. ../lib/topology.sh
fail=0
if ! is_split; then echo "SKIP collapsed topology: one cluster hosts both capabilities by design (ADR-0001)"; exit 0; fi
# Every workload-side probe below treats "no output" as "absent", so first prove the workload cluster answers.
MSYS_NO_PATHCONV=1 kw get --raw /readyz >/dev/null || { echo "FAIL the workload cluster doesn't answer, so the isolation probes would prove nothing"; exit 1; }
crds() { "$1" get crd -o name | sed 's|.*/||' | grep -E '\.(crossplane\.io|upbound\.io)$|^providerconfigs\.|\.cnpg\.io$' || true; }
probe() { # description command-that-prints-findings
  local c w
  c="$(eval "${2//KK/kc}")"; w="$(eval "${2//KK/kw}")"
  [ -n "$c" ] || { echo "FAIL positive control: $1 found nothing on the control cluster, so the probe proves nothing"; fail=1; return; }
  [ -z "$w" ] && echo "PASS no $1 on the workload cluster (control has $(wc -l <<<"$c" | tr -d ' '))" \
    || { echo "FAIL $1 on the workload cluster: $(tr '\n' ' ' <<<"$w")"; fail=1; }
}
probe "Crossplane, provider or composed-database CRDs" 'crds KK'
probe "crossplane-system namespace" 'KK get ns crossplane-system -o name 2>/dev/null || true'
probe "Argo CD cluster credentials (cluster Secrets)" 'KK get secrets -A -l argocd.argoproj.io/secret-type=cluster -o name 2>/dev/null || true'
probe "secret broker seal key" 'KK -n openbao get secret openbao-unseal -o name 2>/dev/null || true'
pcs="$(kw api-resources -o name 2>/dev/null | grep -E '^providerconfigs\.' || true)"
[ -z "$pcs" ] && echo "PASS no ProviderConfig kind is served by the workload cluster" || { echo "FAIL ProviderConfig kinds on the workload cluster: $pcs"; fail=1; }
exit $fail

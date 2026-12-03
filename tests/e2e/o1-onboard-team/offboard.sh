#!/usr/bin/env bash
# Cleanup: remove the team by PR, then the platform team deletes its tenancy Applications (create-update policy, D-049).
set -euo pipefail
. ../lib/gitea.sh
. ../../../repo-coords.env
if gitea GET "/repos/$REPO/contents/platform/tenancy/teams/team-c.yaml?ref=main" | tail -1 | grep -q 200; then
  n="$(pr_delete_file "$REPO" offboard-team-c platform/tenancy/teams/team-c.yaml "Offboard team-c")"
  pr_merge "$REPO" "$n" >/dev/null
  echo "merged offboarding PR #$n"
fi
if ! kc -n argocd delete applications -l platform.example.org/team=team-c --wait=true --timeout=270s; then
  # Show what the finalizers are still waiting on, so a real hang is diagnosable from the CI log.
  kc -n argocd get applications -l platform.example.org/team=team-c -o json \
    | jq -r '.items[] | "\(.metadata.name): \(.metadata.finalizers // []) \(.status.operationState.phase // "") \(.status.operationState.message // "")"' || true
  kc get ns tenant-team-c-dev vault-team-c-dev -o json 2>/dev/null \
    | jq -r '.items[] | "\(.metadata.name): \(.status.phase) \([.status.conditions[]?.message] | join("; "))"' || true
  exit 1
fi
# Split (D-119): the openbao sweep removes the offboarded team's KV mount, policies and roles once its tenant namespace is gone.
if is_split; then
  . ../lib/vault.sh
  rc=0; for _ in $(seq 1 30); do rc=0; bao_mount_exists kv-team-c-dev || rc=$?; [ $rc = 1 ] && break; sleep 10; done
  bao_close
  case $rc in
    1) echo "PASS OpenBao: kv-team-c-dev removed after offboarding (sweep, D-119)" ;;
    0) echo "FAIL OpenBao still has kv-team-c-dev 5 minutes after offboarding"; kc -n openbao logs -l job-name --tail=20 2>/dev/null || true; exit 1 ;;
    *) echo "FAIL couldn't ask OpenBao as openbao-config"; exit 1 ;;
  esac
fi
gitea DELETE /repos/team-c/deploy >/dev/null
gitea DELETE /orgs/team-c >/dev/null
echo "team-c removed"

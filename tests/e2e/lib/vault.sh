#!/usr/bin/env bash
# The team's secret store, as the suites check it (ADR-0002). Collapsed: the vault-<team>-<env> namespace (D-064). Split:
# the kv-<team>-<env> mount in OpenBao on the control cluster (D-113), read with the team's own ESO identities through a
# port-forward, so the checks use no credential the platform doesn't give the team's service accounts.
# Source after topology.sh. Values are never printed; only their presence or a comparison result.
set -euo pipefail
BAO_PORT="${BAO_PORT:-18200}"
_bao_pf=""
bao_open() {
  [ -n "$_bao_pf" ] && return 0
  kc -n openbao port-forward svc/openbao "$BAO_PORT:8200" >/dev/null 2>&1 &
  _bao_pf=$!
  for _ in $(seq 1 30); do curl -s "http://127.0.0.1:$BAO_PORT/v1/sys/health" >/dev/null 2>&1 && return 0; sleep 1; done
  echo "FAIL: no port-forward to openbao/openbao" >&2; return 1
}
bao_close() { [ -n "$_bao_pf" ] && kill "$_bao_pf" 2>/dev/null || true; _bao_pf=""; }
# bao_login <mount> <role> <jwt> → prints the client token, or nothing; the HTTP code goes to stderr's last line on failure.
bao_login() {
  local out code
  out="$(curl -s -w '\n%{http_code}' -X POST -d "$(jq -cn --arg r "$2" --arg j "$3" '{role: $r, jwt: $j}')" \
    "http://127.0.0.1:$BAO_PORT/v1/auth/$1/login")"; code="$(tail -1 <<<"$out")"
  [ "$code" = 200 ] && sed '$d' <<<"$out" | jq -r .auth.client_token || { echo "login $1/$2 → HTTP $code" >&2; return 1; }
}
# bao_read <token> <mount> <key> → prints the HTTP code of reading the key (200, 403, 404)
bao_read() { curl -s -o /dev/null -w '%{http_code}' -H "X-Vault-Token: $1" "http://127.0.0.1:$BAO_PORT/v1/$2/data/$3"; }
_writer_token() { # <team-env>: a client token for the team's writer identity (tenant-<team-env>/eso-vault-writer)
  bao_login kubernetes "tenant-$1-writer" "$(kc -n "tenant-$1" create token eso-vault-writer --duration 10m)"
}
# vault_has <team-env> <key>: the key exists in the team's store
vault_has() {
  if is_split; then
    local t; bao_open && t="$(_writer_token "$1")" && [ "$(bao_read "$t" "kv-$1" "$2")" = 200 ]
  else kc -n "vault-$1" get secret "$2" >/dev/null 2>&1; fi
}
# vault_field <team-env> <key> <field>: prints one field's value (for comparisons; callers don't print it)
vault_field() {
  if is_split; then
    local t; bao_open && t="$(_writer_token "$1")" && curl -s -H "X-Vault-Token: $t" "http://127.0.0.1:$BAO_PORT/v1/kv-$1/data/$2" | jq -r --arg f "$3" '.data.data[$f] // empty'
  else kc -n "vault-$1" get secret "$2" -o jsonpath="{.data.$3}" 2>/dev/null | base64 -d; fi
}
# vault_gone <team-env> <key>: true only on an explicit not-found (an authorization error is not a deletion)
vault_gone() {
  if is_split; then
    local t; bao_open && t="$(_writer_token "$1")" && [ "$(bao_read "$t" "kv-$1" "$2")" = 404 ]
  else local out; out="$(kc -n "vault-$1" get secret "$2" 2>&1)" && return 1; [[ "$out" == *NotFound* || "$out" == *"not found"* ]]; fi
}
# bao_mount_exists <mount>: the mount exists in OpenBao (split). Asks as the platform's own configuration identity
# (openbao/openbao-config, D-119), the identity that creates and sweeps tenant mounts; tenants can't list mounts.
bao_mount_exists() {
  local t; bao_open && t="$(bao_login kubernetes platform-config "$(kc -n openbao create token openbao-config --duration 10m)")" || return 2
  curl -s -H "X-Vault-Token: $t" "http://127.0.0.1:$BAO_PORT/v1/sys/mounts" | jq -e --arg m "$1/" 'has($m) or (.data // {} | has($m))' >/dev/null
}

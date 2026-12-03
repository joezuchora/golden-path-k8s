#!/usr/bin/env bash
# J6: sign in with your team identity (D-115, D-123). Two developers sign in to Keycloak (the local stand-in for Entra ID) with
# a password grant and use the ID token, with no other credential:
#   1. the token carries the team group, and each API server maps it (oidc:<user>, groups [team-x])
#   2. Kubernetes API, workload cluster: dev-a reads team-a-dev, is denied team-b-dev and cluster-scoped reads; dev-b the reverse
#   3. Kubernetes API, control cluster: dev-a reads tenant-team-a-dev and is denied tenant-team-b-dev
#   4. Argo CD API with the same token: dev-a sees project team-a and its XR app, gets 403 on team-b's
#   5. no developer path needs cluster-admin: neither developer can create Deployments or read Secrets in its own namespace
#   6. a Keycloak identity in a privileged-sounding group (kubeadm:cluster-admins, system:masters) is rejected outright:
#      the API servers accept team-* groups only (D-123); the temporary user and groups are removed afterwards
# Tokens and passwords are never printed.
set -euo pipefail
. ../lib/topology.sh; . ../lib/argocd.sh
fail=0
ok() { echo "PASS $*"; }; bad() { echo "FAIL $*"; fail=1; }
KC_PORT=18443
kc -n keycloak get configmap keycloak-ca -o jsonpath='{.data.ca\.crt}' >"/tmp/j6-kc-ca.$$"
kc -n keycloak port-forward svc/keycloak "$KC_PORT:8443" >/dev/null 2>&1 & _kc_pf=$!
trap 'kill $_argo_pf $_kc_pf 2>/dev/null || true; rm -f /tmp/j6-*.$$' EXIT
for _ in $(seq 1 30); do curl -s --cacert "/tmp/j6-kc-ca.$$" "https://127.0.0.1:$KC_PORT/realms/golden-path" >/dev/null && break; sleep 1; done
# id_token <user> → the user's ID token from a password grant on the golden-path client
id_token() {
  local pw; pw="$(kc -n keycloak get secret keycloak-test-users -o jsonpath="{.data.$1}" | base64 -d)"
  curl -s --cacert "/tmp/j6-kc-ca.$$" -d grant_type=password -d client_id=golden-path -d scope=openid \
    --data-urlencode "username=$1" --data-urlencode "password=$pw" \
    "https://127.0.0.1:$KC_PORT/realms/golden-path/protocol/openid-connect/token" | jq -r .id_token
}
# as <context> <token> <kubectl args…>: kubectl with only the bearer token (no client certificate from the kubeconfig)
as() {
  local ctx=$1 tok=$2; shift 2
  local server; server="$(kubectl --kubeconfig "$GP_KUBECONFIG" config view --raw --minify --context "$ctx" -o jsonpath='{.clusters[0].cluster.server}')"
  kubectl --kubeconfig "$GP_KUBECONFIG" config view --raw --minify --context "$ctx" -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' \
    | base64 -d >"/tmp/j6-api-ca.$$"
  kubectl --kubeconfig /dev/null --server "$server" --certificate-authority "/tmp/j6-api-ca.$$" --token "$tok" "$@"
}
claims() { local p; p="$(cut -d. -f2 <<<"$1" | tr '_-' '/+')"; while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; base64 -d <<<"$p"; }
can() { as "$1" "$2" auth can-i "${@:3}" 2>/dev/null || true; }

TA="$(id_token dev-a)"; TB="$(id_token dev-b)"
[ -n "$TA" ] && [ "$TA" != null ] && [ -n "$TB" ] && [ "$TB" != null ] && ok "dev-a and dev-b signed in to Keycloak" || { bad "no ID token from Keycloak"; exit 1; }

echo "== 1. the token carries the team, and the API servers map it"
[ "$(claims "$TA" | jq -c .groups)" = '["team-a"]' ] && ok "dev-a's token: groups [team-a]" || bad "dev-a's groups: $(claims "$TA" | jq -c .groups)"
for ctx in "$GP_CTX_WORKLOADS" "$GP_CTX_CONTROL"; do
  who="$(as "$ctx" "$TA" auth whoami -o json 2>&1 || true)"
  [ "$(jq -r '.status.userInfo.username' <<<"$who" 2>/dev/null)" = oidc:dev-a ] && jq -e '.status.userInfo.groups | index("team-a")' <<<"$who" >/dev/null 2>&1 \
    && ok "$ctx maps dev-a's token to oidc:dev-a in group team-a" || bad "$ctx: whoami → ${who:0:200}"
done

echo "== 2. workload cluster: own namespace only"
[ "$(can "$GP_CTX_WORKLOADS" "$TA" get pods -n team-a-dev)" = yes ] && ok "dev-a can read pods in team-a-dev" || bad "dev-a can't read team-a-dev"
[ "$(can "$GP_CTX_WORKLOADS" "$TA" get pods -n team-b-dev)" = no ] && ok "dev-a is denied team-b-dev" || bad "dev-a can read team-b-dev"
[ "$(can "$GP_CTX_WORKLOADS" "$TB" get pods -n team-b-dev)" = yes ] && ok "dev-b can read pods in team-b-dev" || bad "dev-b can't read team-b-dev"
[ "$(can "$GP_CTX_WORKLOADS" "$TB" get pods -n team-a-dev)" = no ] && ok "dev-b is denied team-a-dev" || bad "dev-b can read team-a-dev"
[ "$(can "$GP_CTX_WORKLOADS" "$TA" list namespaces)" = no ] && ok "dev-a has no cluster-scoped reads" || bad "dev-a can list namespaces"
if out="$(as "$GP_CTX_WORKLOADS" "$TA" get pods -n team-b-dev 2>&1)"; then bad "dev-a listed team-b's pods"
else case "$out" in *Forbidden*|*forbidden*) ok "a real request: dev-a list pods in team-b-dev → Forbidden" ;; *) bad "unexpected: ${out:0:200}" ;; esac; fi

echo "== 3. control cluster: own tenant namespace only"
[ "$(can "$GP_CTX_CONTROL" "$TA" get pods -n tenant-team-a-dev)" = yes ] && ok "dev-a can read pods in tenant-team-a-dev" || bad "dev-a can't read tenant-team-a-dev"
[ "$(can "$GP_CTX_CONTROL" "$TA" get pods -n tenant-team-b-dev)" = no ] && ok "dev-a is denied tenant-team-b-dev" || bad "dev-a can read tenant-team-b-dev"

echo "== 4. Argo CD with the same token"
code() { argo "$1" GET "$2" | tail -1; }
[ "$(code "$TA" /projects/team-a)" = 200 ] && ok "dev-a GET project team-a → 200" || bad "dev-a GET project team-a → $(code "$TA" /projects/team-a)"
[ "$(code "$TA" /projects/team-b)" = 403 ] && ok "dev-a GET project team-b → 403" || bad "dev-a GET project team-b → $(code "$TA" /projects/team-b)"
[ "$(code "$TA" /applications/team-a-xrs-dev)" = 200 ] && ok "dev-a GET application team-a-xrs-dev → 200" || bad "dev-a can't see its own XR app"
[ "$(code "$TA" /applications/team-b-xrs-dev)" = 403 ] && ok "dev-a GET application team-b-xrs-dev → 403" || bad "dev-a sees team-b's XR app"
[ "$(code "$TB" /applications/team-a-xrs-dev)" = 403 ] && ok "dev-b GET application team-a-xrs-dev → 403" || bad "dev-b sees team-a's XR app"
[ "$(argo "$TA" GET /account/can-i/applications/sync/team-b/any | sed '$d')" = '{"value":"no"}' ] && ok "dev-a can't sync team-b's apps" || bad "dev-a can sync team-b's apps"

echo "== 5. no developer path needs cluster-admin; changes go through Git"
[ "$(can "$GP_CTX_WORKLOADS" "$TA" create deployments -n team-a-dev)" = no ] && ok "dev-a can't create Deployments in its own namespace" || bad "dev-a can create Deployments"
[ "$(can "$GP_CTX_WORKLOADS" "$TA" get secrets -n team-a-dev)" = no ] && ok "dev-a can't read Secrets in its own namespace" || bad "dev-a can read Secrets"
[ "$(can "$GP_CTX_WORKLOADS" "$TB" create deployments -n team-b-dev)" = no ] && ok "dev-b can't create Deployments in its own namespace" || bad "dev-b can create Deployments"
[ "$(can "$GP_CTX_WORKLOADS" "$TB" get secrets -n team-b-dev)" = no ] && ok "dev-b can't read Secrets in its own namespace" || bad "dev-b can read Secrets"

echo "== 6. a privileged group name in Keycloak gets nothing"
KC="https://127.0.0.1:$KC_PORT"
adm() { # method path [json]: the Keycloak admin API as the platform's Keycloak admin (test setup only)
  curl -s --cacert "/tmp/j6-kc-ca.$$" -X "$1" -H "Authorization: Bearer $ADMIN" -H 'Content-Type: application/json' ${3:+-d "$3"} "$KC/admin/realms/golden-path$2"
}
ADMIN="$(curl -s --cacert "/tmp/j6-kc-ca.$$" -d grant_type=password -d client_id=admin-cli   --data-urlencode "username=$(kc -n keycloak get secret keycloak-admin -o jsonpath='{.data.username}' | base64 -d)"   --data-urlencode "password=$(kc -n keycloak get secret keycloak-admin -o jsonpath='{.data.password}' | base64 -d)"   "$KC/realms/master/protocol/openid-connect/token" | jq -r .access_token)"
IPW="$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
adm POST /users "$(jq -cn --arg p "$IPW" '{username: "j6-intruder", enabled: true, email: "j6@example.org", emailVerified: true,
  firstName: "J6", lastName: "Intruder", credentials: [{type: "password", value: $p, temporary: false}]}')" >/dev/null
UID_="$(adm GET '/users?username=j6-intruder&exact=true' | jq -r '.[0].id')"
cleanup_intruder() {
  adm DELETE "/users/$UID_" >/dev/null 2>&1 || true
  for n in kubeadm:cluster-admins system:masters; do
    for g in $(adm GET "/groups?search=$n&exact=true" 2>/dev/null | jq -r --arg n "$n" '.[] | select(.name == $n) | .id' 2>/dev/null); do
      adm DELETE "/groups/$g" >/dev/null 2>&1 || true
    done
  done
}
trap 'cleanup_intruder; kill $_argo_pf $_kc_pf 2>/dev/null || true; rm -f /tmp/j6-*.$$' EXIT
for grp in kubeadm:cluster-admins system:masters; do
  adm POST /groups "$(jq -cn --arg n "$grp" '{name: $n}')" >/dev/null
  gid="$(adm GET "/groups?search=$grp&exact=true" | jq -r --arg n "$grp" '.[] | select(.name == $n) | .id')"
  adm PUT "/users/$UID_/groups/$gid" >/dev/null
  TI="$(curl -s --cacert "/tmp/j6-kc-ca.$$" -d grant_type=password -d client_id=golden-path -d scope=openid     --data-urlencode username=j6-intruder --data-urlencode "password=$IPW" "$KC/realms/golden-path/protocol/openid-connect/token" | jq -r .id_token)"
  claims "$TI" | jq -e --arg n "$grp" '.groups | index($n) != null' >/dev/null && ok "control: Keycloak issued a token claiming group $grp"     || bad "the intruder's token doesn't claim $grp, so the denial below would prove nothing"
  for ctx in "$GP_CTX_WORKLOADS" "$GP_CTX_CONTROL"; do
    out="$(as "$ctx" "$TI" auth whoami 2>&1 || true)"
    case "$out" in *Unauthorized*|*unauthorized*) ok "$ctx rejects a token in group $grp (401)" ;; *) bad "$ctx accepted a token in group $grp: ${out:0:160}" ;; esac
  done
  adm DELETE "/users/$UID_/groups/$gid" >/dev/null; adm DELETE "/groups/$gid" >/dev/null
done
exit $fail

#!/usr/bin/env bash
# keycloak.sh: the local identity provider's wiring (D-115, D-123), sourced by infra/kind/bootstrap.sh. Needs ROOT, TOPOLOGY,
# CONTROL, CLUSTERS, k (control kubectl), kc <cluster> (kubectl per cluster) and kind_prefix from bootstrap.sh.
#   kc_pki      before Argo CD: a local CA, Keycloak's serving certificate and admin Secret, in namespace keycloak (control)
#   kc_argocd   the Argo CD values for SSO with Keycloak (issuer, client, the CA as rootCA): prints a values file path
#   kc_wire     after convergence: the test users' passwords (Secret keycloak/keycloak-test-users) and each API server's
#               structured authentication config, which trusts Keycloak as a JWT issuer (F72)
# The CA and keys never leave the clusters and .kube/ (gitignored); nothing here is written to Git.

KC_REALM=golden-path
KC_CLIENT=golden-path
kc_ip() { echo "$(kind_prefix).255.211"; }            # in the control cluster's LoadBalancer pool in both topologies
kc_issuer() { echo "https://$(kc_ip):8443/realms/$KC_REALM"; }
KC_DIR="$ROOT/.kube/keycloak-$TOPOLOGY"

kc_pki() {
  step "Keycloak PKI (D-123): local CA, serving certificate for $(kc_ip), admin Secret, on $CONTROL"
  k create namespace keycloak --dry-run=client -o yaml | k apply -f - >/dev/null
  mkdir -p "$KC_DIR"
  if k -n keycloak get secret keycloak-tls >/dev/null 2>&1; then
    k -n keycloak get configmap keycloak-ca -o jsonpath='{.data.ca\.crt}' >"$KC_DIR/ca.crt"
    echo "exists; reusing its CA"; return 0
  fi
  ( umask 077; cd "$KC_DIR"
    MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:2048 -nodes -days 30 -keyout ca.key -out ca.crt -subj "/CN=golden-path local CA" 2>/dev/null
    printf 'subjectAltName=IP:%s,IP:127.0.0.1,DNS:keycloak.keycloak.svc,DNS:localhost\nextendedKeyUsage=serverAuth\n' "$(kc_ip)" >san.ext
    MSYS_NO_PATHCONV=1 openssl req -newkey rsa:2048 -nodes -keyout tls.key -out tls.csr -subj "/CN=keycloak" 2>/dev/null
    openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 30 -extfile san.ext -out tls.crt 2>/dev/null )
  k -n keycloak create secret tls keycloak-tls --cert="$KC_DIR/tls.crt" --key="$KC_DIR/tls.key" >/dev/null
  k -n keycloak create configmap keycloak-ca --from-file=ca.crt="$KC_DIR/ca.crt" >/dev/null
  k -n keycloak create secret generic keycloak-admin --from-literal=username=kc-admin \
    --from-literal=password="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24)" >/dev/null
  rm -f "$KC_DIR/ca.key" "$KC_DIR/tls.key" "$KC_DIR/tls.csr"   # the CA key isn't kept: a new run issues a new CA
}

kc_argocd() { # → path of an Argo CD values file that turns on SSO with Keycloak
  local f="$KC_DIR/argocd-oidc.yaml"
  jq -n --arg iss "$(kc_issuer)" --arg cid "$KC_CLIENT" --rawfile ca "$KC_DIR/ca.crt" '{configs: {cm: {
      url: "https://argocd.local.test",
      "oidc.config": ({name: "Keycloak", issuer: $iss, clientID: $cid, requestedScopes: ["openid", "profile", "email", "groups"],
                       requestedIDTokenClaims: {groups: {essential: true}}, rootCA: $ca} | tojson)}}}' >"$f"
  echo "$f"
}

kc_wire() {
  step "Keycloak (D-123): test users' passwords, then each API server trusts Keycloak as a JWT issuer"
  k -n keycloak rollout status deploy/keycloak --timeout=600s
  local port=18443 pf admin apw tok u pw id
  k -n keycloak port-forward svc/keycloak "$port:8443" >/dev/null 2>&1 & pf=$!
  for _ in $(seq 1 30); do curl -s --cacert "$KC_DIR/ca.crt" "https://127.0.0.1:$port/realms/$KC_REALM" >/dev/null && break; sleep 2; done
  admin="$(k -n keycloak get secret keycloak-admin -o jsonpath='{.data.username}' | base64 -d)"
  apw="$(k -n keycloak get secret keycloak-admin -o jsonpath='{.data.password}' | base64 -d)"
  tok="$(curl -s --cacert "$KC_DIR/ca.crt" -d grant_type=password -d client_id=admin-cli --data-urlencode "username=$admin" \
    --data-urlencode "password=$apw" "https://127.0.0.1:$port/realms/master/protocol/openid-connect/token" | jq -r .access_token)"
  [ -n "$tok" ] && [ "$tok" != null ] || { kill $pf; echo "FAIL: no Keycloak admin token"; exit 1; }
  local args=()
  for u in dev-a dev-b; do
    pw="$(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
    id="$(curl -s --cacert "$KC_DIR/ca.crt" -H "Authorization: Bearer $tok" "https://127.0.0.1:$port/admin/realms/$KC_REALM/users?username=$u&exact=true" | jq -r '.[0].id')"
    curl -sf --cacert "$KC_DIR/ca.crt" -X PUT -H "Authorization: Bearer $tok" -H 'Content-Type: application/json' \
      -d "$(jq -cn --arg p "$pw" '{type: "password", value: $p, temporary: false}')" \
      "https://127.0.0.1:$port/admin/realms/$KC_REALM/users/$id/reset-password" || { kill $pf; echo "FAIL: set password for $u"; exit 1; }
    args+=(--from-literal="$u=$pw")
  done
  kill $pf 2>/dev/null || true
  k -n keycloak create secret generic keycloak-test-users "${args[@]}" --dry-run=client -o yaml | k apply -f - >/dev/null
  echo "test users dev-a (team-a) and dev-b (team-b): passwords in Secret keycloak/keycloak-test-users"
  local c cfg="$KC_DIR/authn.yaml"
  # Groups map unprefixed, so the tenancy RoleBindings and AppProject roles for team-a apply as they are (D-050); usernames get
  # the oidc: prefix; no token may claim a system: name or group.
  cat >"$cfg" <<EOF
apiVersion: apiserver.config.k8s.io/v1
kind: AuthenticationConfiguration
jwt:
  - issuer:
      url: $(kc_issuer)
      audiences: [$KC_CLIENT]
      certificateAuthority: |
$(sed 's/^/        /' "$KC_DIR/ca.crt")
    claimMappings:
      username: {claim: preferred_username, prefix: "oidc:"}
      groups: {claim: groups, prefix: ""}
    userValidationRules:
      - expression: "!user.username.startsWith('system:')"
        message: a Keycloak identity may not use a system: username
      - expression: "user.groups.all(g, !g.startsWith('system:'))"
        message: a Keycloak identity may not claim a system: group
EOF
  for c in "${CLUSTERS[@]}"; do
    docker exec -i "$c-control-plane" sh -c 'mkdir -p /etc/kubernetes/authn && cat >/etc/kubernetes/authn/config.yaml' <"$cfg"
    # Once per node: the flag and a read-only hostPath for the file. kubelet restarts the API server on the manifest change;
    # later changes to the file are picked up without a restart (F72).
    MSYS_NO_PATHCONV=1 docker exec "$c-control-plane" sh -c '
      m=/etc/kubernetes/manifests/kube-apiserver.yaml
      grep -q -- "--authentication-config=" $m && exit 0
      sed -i "s#^    - kube-apiserver\$#    - kube-apiserver\n    - --authentication-config=/etc/kubernetes/authn/config.yaml#" $m
      sed -i "s#^    volumeMounts:\$#    volumeMounts:\n    - mountPath: /etc/kubernetes/authn\n      name: authn\n      readOnly: true#" $m
      sed -i "s#^  volumes:\$#  volumes:\n  - hostPath:\n      path: /etc/kubernetes/authn\n      type: DirectoryOrCreate\n    name: authn#" $m
      echo "  patched $m"'
  done
  for c in "${CLUSTERS[@]}"; do
    for _ in $(seq 1 60); do MSYS_NO_PATHCONV=1 kc "$c" get --raw /readyz >/dev/null 2>&1 && break; sleep 5; done
    MSYS_NO_PATHCONV=1 kc "$c" get --raw /readyz >/dev/null || { echo "FAIL: $c API server not ready after the authentication config"; exit 1; }
  done
  echo "API servers trust $(kc_issuer) (audience $KC_CLIENT)"
}

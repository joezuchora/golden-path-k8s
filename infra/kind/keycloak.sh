#!/usr/bin/env bash
# keycloak.sh: the local identity provider's wiring (D-115, D-123), sourced by infra/kind/bootstrap.sh. Needs ROOT, TOPOLOGY,
# CONTROL, CLUSTERS, k (control kubectl), kc <cluster> (kubectl per cluster), step and kind_prefix from bootstrap.sh.
#   kc_pki      before Argo CD: a local CA (1 year, renewed a week before expiry), Keycloak's serving certificate, its admin
#               Secret and the test users' passwords (Secret keycloak/keycloak-test-users), in namespace keycloak (control)
#   kc_argocd   the Argo CD values for SSO with Keycloak (issuer, client, the CA as rootCA): prints a values file path
#   kc_wire     right after kc_pki, before Argo CD and any webhook exist (the switch restarts the API servers): each API
#               server's structured authentication config, which trusts Keycloak as a JWT issuer (F72, F78), written to its
#               node and switched on with one atomic manifest change. It needs only the CA, not a running Keycloak.
# The CA key isn't kept; nothing here is written to Git.

KC_REALM=golden-path
KC_CLIENT=golden-path
kc_ip() { echo "$(kind_prefix).255.211"; }   # the reserved fixed-address pool on the control cluster, both topologies
kc_issuer() { echo "https://$(kc_ip):8443/realms/$KC_REALM"; }
KC_DIR="$ROOT/.kube/keycloak-$TOPOLOGY"
kc_rand() { head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24; }

kc_pki() {
  step "Keycloak PKI (D-123): local CA, serving certificate for $(kc_ip), admin and test-user Secrets, on $CONTROL"
  k create namespace keycloak --dry-run=client -o yaml | k apply -f - >/dev/null
  mkdir -p "$KC_DIR"
  # The test users' passwords: the realm import resolves them from this Secret at every Keycloak start (D-123).
  k -n keycloak get secret keycloak-test-users >/dev/null 2>&1 || \
    k -n keycloak create secret generic keycloak-test-users --from-literal=dev-a="$(kc_rand)" --from-literal=dev-b="$(kc_rand)" >/dev/null
  k -n keycloak get secret keycloak-admin >/dev/null 2>&1 || \
    k -n keycloak create secret generic keycloak-admin --from-literal=username=kc-admin --from-literal=password="$(kc_rand)" >/dev/null
  if k -n keycloak get secret keycloak-tls >/dev/null 2>&1; then
    k -n keycloak get secret keycloak-tls -o jsonpath='{.data.tls\.crt}' | base64 -d >"$KC_DIR/tls.crt"
    if openssl x509 -checkend 604800 -noout -in "$KC_DIR/tls.crt" >/dev/null; then
      k -n keycloak get configmap keycloak-ca -o jsonpath='{.data.ca\.crt}' >"$KC_DIR/ca.crt"
      echo "exists, valid for more than a week; reusing its CA"; return 0
    fi
    echo "the serving certificate expires within a week: issuing a new CA and certificate"
    k -n keycloak delete secret keycloak-tls >/dev/null; k -n keycloak delete configmap keycloak-ca --ignore-not-found >/dev/null
  fi
  ( umask 077; cd "$KC_DIR"
    MSYS_NO_PATHCONV=1 openssl req -x509 -newkey rsa:2048 -nodes -days 365 -keyout ca.key -out ca.crt -subj "/CN=golden-path local CA" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
    printf 'subjectAltName=IP:%s,IP:127.0.0.1,DNS:keycloak.keycloak.svc,DNS:localhost\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' "$(kc_ip)" >san.ext
    MSYS_NO_PATHCONV=1 openssl req -newkey rsa:2048 -nodes -keyout tls.key -out tls.csr -subj "/CN=keycloak" 2>/dev/null
    openssl x509 -req -in tls.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -extfile san.ext -out tls.crt 2>/dev/null )
  k -n keycloak create secret tls keycloak-tls --cert="$KC_DIR/tls.crt" --key="$KC_DIR/tls.key" >/dev/null
  k -n keycloak create configmap keycloak-ca --from-file=ca.crt="$KC_DIR/ca.crt" >/dev/null
  rm -f "$KC_DIR/ca.key" "$KC_DIR/tls.key" "$KC_DIR/tls.csr"   # the CA key isn't kept: a renewal issues a new CA
}

kc_argocd() { # → path of an Argo CD values file that makes Argo CD trust Keycloak's ID tokens (D-123)
  local f="$KC_DIR/argocd-oidc.yaml"
  jq -n --arg iss "$(kc_issuer)" --arg cid "$KC_CLIENT" --rawfile ca "$KC_DIR/ca.crt" '{configs: {cm: {
      url: "https://argocd.local.test",
      "oidc.config": ({name: "Keycloak", issuer: $iss, clientID: $cid, requestedScopes: ["openid", "profile", "email", "groups"],
                       requestedIDTokenClaims: {groups: {essential: true}}, rootCA: $ca} | tojson)}}}' >"$f"
  echo "$f"
}

kc_wire() {
  step "Keycloak (D-123): each API server trusts Keycloak as a JWT issuer"
  local c cfg="$KC_DIR/authn.yaml"
  # Groups map unprefixed, so the tenancy RoleBindings and AppProject roles for team-a apply as they are (D-050). That makes
  # the group names an allowlist: a token is accepted only if every group is a team-* group, so no Keycloak group can map to
  # system:masters, kubeadm:cluster-admins or any other privileged group (F78). Usernames get the oidc: prefix.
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
      - expression: "user.username.startsWith('oidc:')"
        message: a Keycloak identity's username must carry the oidc prefix
      - expression: "user.groups.all(g, g.matches('^team-[a-z0-9-]+$'))"
        message: a Keycloak identity may only claim team groups (team-*)
EOF
  for c in "${CLUSTERS[@]}"; do
    docker exec -i "$c-control-plane" sh -c 'mkdir -p /etc/kubernetes/authn && cat >/etc/kubernetes/authn/config.yaml' <"$cfg"
    # Switch the API server on to the file once: patch a copy outside the watched manifests directory, check all three edits,
    # keep a backup, and move it in with one rename, so kubelet restarts the API server exactly once. Later edits to the file
    # are reloaded without a restart (F78).
    local before; before="$(MSYS_NO_PATHCONV=1 docker exec "$c-control-plane" crictl ps --name kube-apiserver -q 2>/dev/null | head -1)"
    local res; res="$(MSYS_NO_PATHCONV=1 docker exec "$c-control-plane" sh -ec '
      m=/etc/kubernetes/manifests/kube-apiserver.yaml
      grep -q -- "--authentication-config=" $m && { echo unchanged; exit 0; }
      cp $m /etc/kubernetes/kube-apiserver.yaml.before-authn
      t=/etc/kubernetes/kube-apiserver.yaml.new
      sed -e "s#^    - kube-apiserver\$#    - kube-apiserver\n    - --authentication-config=/etc/kubernetes/authn/config.yaml#" \
          -e "s#^    volumeMounts:\$#    volumeMounts:\n    - mountPath: /etc/kubernetes/authn\n      name: authn\n      readOnly: true#" \
          -e "s#^  volumes:\$#  volumes:\n  - hostPath:\n      path: /etc/kubernetes/authn\n      type: DirectoryOrCreate\n    name: authn#" $m >$t
      grep -q -- "--authentication-config=/etc/kubernetes/authn/config.yaml" $t && grep -q "mountPath: /etc/kubernetes/authn" $t \
        && grep -q "path: /etc/kubernetes/authn" $t || { rm -f $t; echo "patch-failed"; exit 1; }
      mv $t $m; echo patched')" || { echo "FAIL: couldn't patch $c's kube-apiserver manifest ($res); it is unchanged"; exit 1; }
    echo "  $c: kube-apiserver manifest $res"
    if [ "$res" = patched ]; then
      local now="" i
      for i in $(seq 1 60); do
        now="$(MSYS_NO_PATHCONV=1 docker exec "$c-control-plane" crictl ps --name kube-apiserver --state running -q 2>/dev/null | head -1)"
        [ -n "$now" ] && [ "$now" != "$before" ] && break; sleep 5
      done
      [ -n "$now" ] && [ "$now" != "$before" ] || { echo "FAIL: $c's API server didn't restart with the authentication config. Recover: docker exec $c-control-plane cp /etc/kubernetes/kube-apiserver.yaml.before-authn /etc/kubernetes/manifests/kube-apiserver.yaml"; exit 1; }
    fi
    for _ in $(seq 1 60); do MSYS_NO_PATHCONV=1 kc "$c" get --raw /readyz >/dev/null 2>&1 && break; sleep 5; done
    MSYS_NO_PATHCONV=1 kc "$c" get --raw /readyz >/dev/null || { echo "FAIL: $c's API server isn't ready after the authentication config. Recover: docker exec $c-control-plane cp /etc/kubernetes/kube-apiserver.yaml.before-authn /etc/kubernetes/manifests/kube-apiserver.yaml"; exit 1; }
  done
  echo "API servers trust $(kc_issuer) (audience $KC_CLIENT, team-* groups only)"
}

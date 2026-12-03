# Local foundations as code (D-114, D-122, ADR-0015): the kind clusters of the chosen topology, Cilium, Gitea, Argo CD, the
# cluster Secrets with their capability labels (D-023) and, in split, the hub's identity on gp-wl1 and OpenBao's seal key.
# Steps that need CRDs created at runtime, Git content, or a wait run through infra/kind/bootstrap.sh subcommands as
# terraform_data, so `make local-up` and `make kind-up` build the same platform. Cost: $0. State is local and gitignored; it
# holds the Gitea admin password, the spoke token and the OpenBao seal key, like the clusters themselves (D-122).

locals {
  root  = abspath("${path.module}/../../..")
  split = var.topology == "split"

  clusters = local.split ? {
    "gp-control" = { workers = 1, issuer = "https://gp-control.kind.internal" }
    "gp-wl1"     = { workers = 1, issuer = "https://gp-wl1.kind.internal" }
    } : {
    "golden-path" = { workers = 2, issuer = "" }
  }
  control   = local.split ? "gp-control" : "golden-path"
  workloads = local.split ? "gp-wl1" : "golden-path"

  # ADR-0007 ownership labels on every Kubernetes object Terraform creates. Deliberately no platform.example.org/team: that
  # label marks a tenant namespace, which admission policies and the shared gateway treat as a team's (D-122).
  platform_labels = {
    "platform.example.org/owner"               = "platform-oncall"
    "platform.example.org/cost-center"         = var.platform_cost_center
    "platform.example.org/data-classification" = "internal"
    "platform.example.org/env"                 = "local"
    "platform.example.org/managed-by"          = "terraform"
  }

  coords   = { for l in split("\n", file("${local.root}/repo-coords.env")) : trimspace(split("=", l)[0]) => trimspace(join("=", slice(split("=", l), 1, length(split("=", l))))) if length(split("=", l)) > 1 && !startswith(trimspace(l), "#") }
  gitea    = "http://gitea-http.gitea.svc:3000"
  repo_url = "${local.gitea}/${local.coords["REPO"]}.git"
  annotations = {
    "platform.example.org/profile"           = "kind"
    "platform.example.org/platform-repo"     = local.repo_url
    "platform.example.org/platform-revision" = "main"
    "platform.example.org/git-base"          = local.gitea
  }
  bootstrap = "bash '${local.root}/infra/kind/bootstrap.sh'"
  step_env  = { TOPOLOGY = var.topology, KUBECONFIG = var.kubeconfig_path }
}

resource "kind_cluster" "this" {
  for_each        = local.clusters
  name            = each.key
  node_image      = var.kind_node_image
  wait_for_ready  = false # Cilium makes the nodes Ready
  kubeconfig_path = "${local.root}/.kube/tf-${each.key}.yaml"

  kind_config {
    kind        = "Cluster"
    api_version = "kind.x-k8s.io/v1alpha4"
    networking {
      disable_default_cni = true
      kube_proxy_mode     = "none"
    }
    node {
      role = "control-plane"
      # Split: each cluster's own service-account issuer, as each AKS cluster has its own OIDC issuer (D-112, J5).
      kubeadm_config_patches = each.value.issuer == "" ? [] : [<<-EOT
        kind: ClusterConfiguration
        apiServer:
          extraArgs:
            - name: service-account-issuer
              value: ${each.value.issuer}
        EOT
      ]
    }
    dynamic "node" {
      for_each = range(each.value.workers)
      content {
        role = "worker"
      }
    }
  }
}

# Every in-cluster resource is replaced with its cluster (replace_triggered_by), so a new node image or kind config
# rebuilds the platform in order instead of leaving an empty cluster behind.
resource "terraform_data" "clusters" {
  input = join(",", [for k, c in kind_cluster.this : "${k}=${c.id}"])
}

# The kind network's /16 prefix and gp-wl1's address on it (kind doesn't expose the internal endpoint).
data "external" "docker" {
  program    = ["bash", "${path.module}/docker-facts.sh", local.workloads]
  depends_on = [kind_cluster.this]
}

# --- Gateway API CRDs (before Cilium, which enables its Gateway API on them), then Cilium per cluster, then LB pools.
resource "terraform_data" "gateway_crds" {
  triggers_replace = [for c in kind_cluster.this : c.id]
  provisioner "local-exec" {
    command     = "${local.bootstrap} tf-gateway-crds"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
}

locals {
  cilium_values = [
    file("${local.root}/platform/components/cilium/values.yaml"),
    file("${local.root}/platform/components/cilium/values-kind.yaml"),
  ]
  # Split: LoadBalancer IPs are announced on the kind network (L2), so gp-wl1 reaches OpenBao and databases (D-113, D-121).
  cilium_split = local.split ? [
    { name = "l2announcements.enabled", value = "true" },
    { name = "externalIPs.enabled", value = "true" },
    { name = "k8sClientRateLimit.qps", value = "20" },
    { name = "k8sClientRateLimit.burst", value = "40" },
  ] : []
}

resource "helm_release" "cilium_control" {
  provider   = helm.control
  name       = "cilium"
  repository = "oci://quay.io/cilium/charts"
  chart      = "cilium"
  version    = var.cilium_chart_version
  namespace  = "kube-system"
  values     = local.cilium_values
  set        = concat([{ name = "k8sServiceHost", value = "${local.control}-control-plane" }], local.cilium_split)
  timeout    = 600
  depends_on = [terraform_data.gateway_crds]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "helm_release" "cilium_workloads" {
  count      = local.split ? 1 : 0
  provider   = helm.workloads
  name       = "cilium"
  repository = "oci://quay.io/cilium/charts"
  chart      = "cilium"
  version    = var.cilium_chart_version
  namespace  = "kube-system"
  values     = local.cilium_values
  set        = concat([{ name = "k8sServiceHost", value = "${local.workloads}-control-plane" }], local.cilium_split)
  timeout    = 600
  depends_on = [terraform_data.gateway_crds]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "terraform_data" "lb_pools" {
  triggers_replace = [terraform_data.clusters.id, helm_release.cilium_control.metadata.revision]
  provisioner "local-exec" {
    command     = "${local.bootstrap} tf-lb-pools"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
  depends_on = [helm_release.cilium_workloads]
}

# --- Gitea (the kind Git host, D-043) and Argo CD on the control cluster.
resource "kubernetes_namespace_v1" "gitea" {
  provider = kubernetes.control
  metadata {
    name   = "gitea"
    labels = local.platform_labels
  }
  depends_on = [terraform_data.keycloak_wire]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "random_password" "gitea_admin" {
  length  = 24
  special = false
}

resource "kubernetes_secret_v1" "gitea_admin" {
  provider = kubernetes.control
  metadata {
    name      = "gitea-admin"
    namespace = kubernetes_namespace_v1.gitea.metadata[0].name
    labels    = local.platform_labels
  }
  data = { username = "gitea_admin", password = "${random_password.gitea_admin.result}Aa1!" }
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "helm_release" "gitea" {
  provider   = helm.control
  name       = "gitea"
  repository = "https://dl.gitea.com/charts/"
  chart      = "gitea"
  version    = var.gitea_chart_version
  namespace  = kubernetes_namespace_v1.gitea.metadata[0].name
  values     = [file("${local.root}/platform/bootstrap/gitea-values-kind.yaml")]
  timeout    = 600
  depends_on = [kubernetes_secret_v1.gitea_admin]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "kubernetes_namespace_v1" "argocd" {
  provider = kubernetes.control
  metadata {
    name   = "argocd"
    labels = local.platform_labels
  }
  depends_on = [terraform_data.keycloak_wire]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

# --- Keycloak's local CA, serving certificate and admin Secret (D-123), before Argo CD, which trusts the CA for SSO.
resource "terraform_data" "keycloak_pki" {
  triggers_replace = [helm_release.cilium_control.id]
  provisioner "local-exec" {
    command     = "${local.bootstrap} tf-keycloak-pki"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
  depends_on = [terraform_data.lb_pools]
}

# Each API server's trust in Keycloak (D-123). It restarts the API servers, so it runs before anything else is created in
# the clusters; every in-cluster resource after Cilium and the LB pools depends on it.
resource "terraform_data" "keycloak_wire" {
  triggers_replace = [terraform_data.keycloak_pki.id]
  provisioner "local-exec" {
    command     = "${local.bootstrap} tf-keycloak-wire"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
}

data "kubernetes_config_map_v1" "keycloak_ca" {
  provider = kubernetes.control
  metadata {
    name      = "keycloak-ca"
    namespace = "keycloak"
  }
  depends_on = [terraform_data.keycloak_pki]
}

locals {
  keycloak_ip     = "${data.external.docker.result.prefix}.255.211"
  keycloak_issuer = "https://${local.keycloak_ip}:8443/realms/golden-path"
}

resource "helm_release" "argocd" {
  provider   = helm.control
  name       = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = var.argocd_chart_version
  namespace  = kubernetes_namespace_v1.argocd.metadata[0].name
  values = [
    file("${local.root}/platform/bootstrap/argocd-values.yaml"),
    file("${local.root}/platform/bootstrap/argocd-values-kind.yaml"),
    # SSO with Keycloak (D-123), as infra/kind/keycloak.sh writes it for the bash bootstrap.
    yamlencode({ configs = { cm = {
      url = "https://argocd.local.test"
      "oidc.config" = jsonencode({ name = "Keycloak", issuer = local.keycloak_issuer, clientID = "golden-path",
        requestedScopes = ["openid", "profile", "email", "groups"],
      requestedIDTokenClaims = { groups = { essential = true } }, rootCA = data.kubernetes_config_map_v1.keycloak_ca.data["ca.crt"] })
    } } }),
  ]
  # Split: the hub's application controller caches both clusters' resources (OOM-killed at 1 GiB, D-119).
  set     = local.split ? [{ name = "controller.resources.limits.memory", value = "2Gi" }] : []
  timeout = 600
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

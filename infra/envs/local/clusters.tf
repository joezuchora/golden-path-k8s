# The cluster Secrets (D-023), the hub's identity on gp-wl1 and OpenBao's seal key (split), then Git content and convergence.

# --- Split: Argo CD's identity on gp-wl1 (D-119), the same scoped ClusterRole as infra/kind/argocd-manager.yaml.
resource "kubernetes_service_account_v1" "argocd_manager" {
  count    = local.split ? 1 : 0
  provider = kubernetes.workloads
  metadata {
    name      = "argocd-manager"
    namespace = "kube-system"
    labels    = local.platform_labels
  }
  depends_on = [helm_release.cilium_workloads]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "kubernetes_cluster_role_v1" "argocd_manager" {
  count    = local.split ? 1 : 0
  provider = kubernetes.workloads
  metadata {
    name   = "argocd-manager"
    labels = local.platform_labels
  }
  rule {
    api_groups = ["*"]
    resources  = ["*"]
    verbs      = ["get", "list", "watch", "create", "update", "patch", "delete", "deletecollection"]
  }
  rule {
    api_groups = ["rbac.authorization.k8s.io"]
    resources  = ["clusterroles", "roles", "clusterrolebindings", "rolebindings"]
    verbs      = ["escalate", "bind"]
  }
  rule {
    non_resource_urls = ["*"]
    verbs             = ["get"]
  }
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "kubernetes_cluster_role_binding_v1" "argocd_manager" {
  count    = local.split ? 1 : 0
  provider = kubernetes.workloads
  metadata {
    name   = "argocd-manager"
    labels = local.platform_labels
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.argocd_manager[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.argocd_manager[0].metadata[0].name
    namespace = "kube-system"
  }
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "kubernetes_secret_v1" "argocd_manager_token" {
  count    = local.split ? 1 : 0
  provider = kubernetes.workloads
  metadata {
    name        = "argocd-manager-token"
    namespace   = "kube-system"
    labels      = local.platform_labels
    annotations = { "kubernetes.io/service-account.name" = kubernetes_service_account_v1.argocd_manager[0].metadata[0].name }
  }
  type                           = "kubernetes.io/service-account-token"
  wait_for_service_account_token = true
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

# --- Split: OpenBao's static seal key (D-113). Generated here, so it lives in the (local, gitignored) state too.
resource "kubernetes_namespace_v1" "openbao" {
  count    = local.split ? 1 : 0
  provider = kubernetes.control
  metadata {
    name   = "openbao"
    labels = local.platform_labels
  }
  depends_on = [helm_release.cilium_control]
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

resource "random_bytes" "openbao_unseal" {
  count  = local.split ? 1 : 0
  length = 32
}

resource "kubernetes_secret_v1" "openbao_unseal" {
  count    = local.split ? 1 : 0
  provider = kubernetes.control
  metadata {
    name      = "openbao-unseal"
    namespace = kubernetes_namespace_v1.openbao[0].metadata[0].name
    labels    = local.platform_labels
  }
  binary_data = { key = random_bytes.openbao_unseal[0].base64 }
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

# --- Cluster Secrets with capability labels (D-023) and the per-environment values that aren't in Git (D-081).
locals {
  prefix   = data.external.docker.result.prefix
  wl1_host = "https://${data.external.docker.result.ip}:6443"
  bao_lb   = "${local.prefix}.255.210"
  secrets = local.split ? {
    "cluster-gp-control" = {
      labels = { "platform.example.org/hosts-control-plane" = "true" }
      annotations = {
        "platform.example.org/platform-values" = jsonencode({
          openbao = { enabled = true, loadBalancerIP = local.bao_lb,
          spokes = [{ name = "gp-wl1", host = local.wl1_host, caCert = kind_cluster.this["gp-wl1"].cluster_ca_certificate }] }
          local    = { issuers = [{ cluster = "gp-wl1", issuer = local.clusters["gp-wl1"].issuer }], databaseExposure = "loadBalancer" }
          keycloak = { enabled = true, loadBalancerIP = local.keycloak_ip }
        })
        "platform.example.org/tenancy-values" = yamlencode({ secrets = { backend = "openbao", openbao = {
        server = "http://openbao.openbao.svc:8200", authMount = "kubernetes", readerMounts = ["kubernetes-gp-wl1"] } } })
      }
      data = { name = "gp-control", server = "https://kubernetes.default.svc", config = jsonencode({ tlsClientConfig = { insecure = false } }) }
    }
    "cluster-gp-wl1" = {
      labels = { "platform.example.org/hosts-workloads" = "true", "platform.example.org/workload-group" = "shared" }
      annotations = {
        "platform.example.org/tenancy-values" = yamlencode({ secrets = { backend = "openbao", openbao = {
        server = "http://${local.bao_lb}:8200", authMount = "kubernetes-gp-wl1" } } })
        "platform.example.org/golden-service-values" = jsonencode({ platform = { dependencyEgress = "cidr", dependencyCIDRs = ["${local.prefix}.255.192/27"] } })
      }
      data = { name = "gp-wl1", server = local.wl1_host, config = jsonencode({
        bearerToken     = try(kubernetes_secret_v1.argocd_manager_token[0].data.token, "")
        tlsClientConfig = { insecure = false, caData = base64encode(kind_cluster.this["gp-wl1"].cluster_ca_certificate) }
      }) }
    }
    } : {
    # Same as platform/bootstrap/cluster-kind.yaml.
    "cluster-in-cluster" = {
      labels = { "platform.example.org/hosts-control-plane" = "true", "platform.example.org/hosts-workloads" = "true",
      "platform.example.org/workload-group" = "shared" }
      annotations = {
        "platform.example.org/golden-service-values" = jsonencode({ platform = { dependencyEgress = "inCluster", dependencyCIDRs = [] } })
        "platform.example.org/platform-values"       = jsonencode({ keycloak = { enabled = true, loadBalancerIP = local.keycloak_ip } })
      }
      data = { name = "in-cluster", server = "https://kubernetes.default.svc", config = jsonencode({ tlsClientConfig = { insecure = false } }) }
    }
  }
}

resource "kubernetes_secret_v1" "cluster" {
  for_each = local.secrets
  provider = kubernetes.control
  metadata {
    name        = each.key
    namespace   = kubernetes_namespace_v1.argocd.metadata[0].name
    labels      = merge(local.platform_labels, { "argocd.argoproj.io/secret-type" = "cluster" }, each.value.labels)
    annotations = merge(local.annotations, each.value.annotations)
  }
  data = each.value.data
  lifecycle {
    replace_triggered_by = [terraform_data.clusters]
  }
}

# --- Git content (the platform snapshot, team repos, notification bot) and the root app, then wait for convergence.
resource "terraform_data" "gitops" {
  triggers_replace = [terraform_data.clusters.id, helm_release.gitea.metadata.revision, helm_release.argocd.metadata.revision]
  provisioner "local-exec" {
    command     = "${local.bootstrap} tf-gitops"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
  depends_on = [kubernetes_secret_v1.cluster, terraform_data.lb_pools, kubernetes_secret_v1.openbao_unseal]
}

resource "terraform_data" "converge" {
  triggers_replace = [terraform_data.gitops.id]
  provisioner "local-exec" {
    command     = "${local.bootstrap} converge"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
}

# Test users' passwords and each API server's trust in Keycloak (D-123), once Keycloak runs.
resource "terraform_data" "keycloak_wire" {
  triggers_replace = [terraform_data.converge.id]
  provisioner "local-exec" {
    command     = "${local.bootstrap} tf-keycloak-wire"
    interpreter = ["bash", "-c"]
    environment = local.step_env
  }
}

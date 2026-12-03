# One provider pair per role (D-023): control and workloads. In the collapsed topology both point at the one cluster.
locals {
  ctl = kind_cluster.this[local.control]
  wl  = kind_cluster.this[local.workloads]
}

provider "kind" {}

provider "kubernetes" {
  alias                  = "control"
  host                   = local.ctl.endpoint
  client_certificate     = local.ctl.client_certificate
  client_key             = local.ctl.client_key
  cluster_ca_certificate = local.ctl.cluster_ca_certificate
}

provider "kubernetes" {
  alias                  = "workloads"
  host                   = local.wl.endpoint
  client_certificate     = local.wl.client_certificate
  client_key             = local.wl.client_key
  cluster_ca_certificate = local.wl.cluster_ca_certificate
}

provider "helm" {
  alias = "control"
  kubernetes = {
    host                   = local.ctl.endpoint
    client_certificate     = local.ctl.client_certificate
    client_key             = local.ctl.client_key
    cluster_ca_certificate = local.ctl.cluster_ca_certificate
  }
}

provider "helm" {
  alias = "workloads"
  kubernetes = {
    host                   = local.wl.endpoint
    client_certificate     = local.wl.client_certificate
    client_key             = local.wl.client_key
    cluster_ca_certificate = local.wl.cluster_ca_certificate
  }
}

# Pins (D-039, D-114): newest stable release at least 14 days old on 2026-12-03. kind v0.13.0 (2026-10-22, a community fork,
# F74), helm v3.3.0 (2026-09-02), kubernetes v3.5.0 (2026-11-05; v3.6.0 is 6 days old), random v3.9.1 (as sandbox), external
# v2.4.2 (2026-09-11). Engine: Terraform v1.17.1 (D-088), pinned in tools/versions.env.
terraform {
  required_version = ">= 1.6.0"
  required_providers {
    kind = {
      source  = "tehcyx/kind"
      version = "= 0.13.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "= 3.5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "= 3.9.1"
    }
    external = {
      source  = "hashicorp/external"
      version = "= 2.4.2"
    }
  }
}

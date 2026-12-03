variable "topology" {
  description = "collapsed (one cluster, golden-path) or split (gp-control + gp-wl1), D-112."
  type        = string
  default     = "collapsed"
  validation {
    condition     = contains(["collapsed", "split"], var.topology)
    error_message = "The topology must be collapsed or split."
  }
}

variable "kubeconfig_path" {
  description = "The kubeconfig the Makefile and the e2e suites use (.kube/golden-path.yaml or .kube/gp-split.yaml)."
  type        = string
}

# Versions come from tools/versions.env through TF_VAR_* (the Makefile exports them), so there is one source of pins (D-039).
variable "kind_node_image" {
  description = "The kindest/node image, digest-pinned (KIND_NODE_IMAGE)."
  type        = string
}

variable "cilium_chart_version" {
  description = "CILIUM_CHART_VERSION."
  type        = string
}

variable "gitea_chart_version" {
  description = "GITEA_CHART_VERSION."
  type        = string
}

variable "argocd_chart_version" {
  description = "ARGOCD_CHART_VERSION."
  type        = string
}

variable "platform_cost_center" {
  description = "The cost center of platform-owned objects (ADR-0007)."
  type        = string
  default     = "cc-platform"
}

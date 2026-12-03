output "clusters" {
  description = "The kind clusters of this topology and their API endpoints on the host."
  value       = { for k, c in kind_cluster.this : k => c.endpoint }
}

output "kubeconfig" {
  description = "The kubeconfig the Makefile and the e2e suites use."
  value       = var.kubeconfig_path
}

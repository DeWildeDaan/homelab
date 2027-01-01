# Sensitive; only ever read from the encrypted state:
#   tofu output -raw kubeconfig > ../../.generated/kubeconfig   (git-ignored)
output "kubeconfig" {
  description = "Admin kubeconfig."
  value       = module.talos_cluster.kubeconfig
  sensitive   = true
}

output "talosconfig" {
  description = "talosctl client configuration."
  value       = module.talos_cluster.talosconfig
  sensitive   = true
}

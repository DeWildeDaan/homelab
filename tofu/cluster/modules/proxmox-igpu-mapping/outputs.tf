output "name" {
  description = "Mapping name to pass to the VM module."
  value       = proxmox_hardware_mapping_pci.this.name
}

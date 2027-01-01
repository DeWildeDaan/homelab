# Cluster-level PCI resource mapping for the Intel iGPU. A mapping (not a raw
# hostpci id) is what an API token may use (docs/talos-architecture.md 2.3).
resource "proxmox_hardware_mapping_pci" "this" {
  name    = var.name
  comment = "Intel iGPU passthrough, managed by OpenTofu"

  map = [for host in var.proxmox_nodes : {
    node         = host
    id           = var.device_id
    path         = var.pci_path
    subsystem_id = var.subsystem_id
    iommu_group  = var.iommu_group
  }]
}

module "talos_image" {
  source = "./modules/talos-image"

  extensions    = local.extensions
  talos_version = var.talos_version
  proxmox_nodes = local.proxmox_nodes
  datastore_id  = var.datastore_iso
}

module "igpu_mapping" {
  source = "./modules/proxmox-igpu-mapping"
  count  = var.igpu != null && length(var.igpu_nodes) > 0 ? 1 : 0

  name          = "igpu"
  proxmox_nodes = toset([for k in var.igpu_nodes : var.nodes[k].proxmox_node])
  pci_path      = var.igpu.pci_path
  device_id     = var.igpu.device_id
  subsystem_id  = var.igpu.subsystem_id
  iommu_group   = var.igpu.iommu_group
}

module "vm" {
  source   = "./modules/proxmox-vm"
  for_each = var.nodes

  name          = "talos-${each.key}"
  node_name     = each.value.proxmox_node
  vm_id         = each.value.vm_id
  mac_address   = each.value.mac
  ip_address    = each.value.ip
  prefix_length = var.prefix_length
  gateway       = var.gateway
  nameservers   = var.nameservers
  iso_file_id   = module.talos_image.iso_file_ids[each.value.proxmox_node]
  datastore_id  = var.datastore_vm
  bridge        = var.bridge
  bios          = var.bios
  machine       = var.machine
  cores         = var.cores
  memory_mb     = var.memory_mb
  os_disk_gb    = var.os_disk_gb
  data_disk_gb  = var.data_disk_gb
  igpu_mapping  = contains(var.igpu_nodes, each.key) ? module.igpu_mapping[0].name : null
}

module "talos_cluster" {
  source = "./modules/talos-cluster"

  cluster_name    = var.cluster_name
  talos_version   = var.talos_version
  vip             = var.vip
  gateway         = var.gateway
  prefix_length   = var.prefix_length
  nameservers     = var.nameservers
  installer_image = module.talos_image.installer_image
  cluster_patches = local.cluster_patches
  bootstrap_node  = local.bootstrap_node
  nodes           = { for k, n in var.nodes : k => { ip = n.ip, mac = n.mac } }

  # The VMs must exist (and boot the ISO) before the config is applied.
  depends_on = [module.vm]
}

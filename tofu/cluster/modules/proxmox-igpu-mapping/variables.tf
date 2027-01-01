variable "name" {
  description = "Mapping name, referenced by the VM's hostpci block."
  type        = string
}

variable "proxmox_nodes" {
  description = "Proxmox hosts that get a map entry (all assumed to have identical hardware)."
  type        = set(string)
}

variable "pci_path" {
  description = "PCI address of the iGPU on the host, e.g. 0000:00:02.0."
  type        = string
}

variable "device_id" {
  description = "Vendor:device ID from `lspci -nn`, e.g. 8086:5912."
  type        = string
}

variable "subsystem_id" {
  description = "Subsystem vendor:device ID from `lspci -nnv`."
  type        = string
}

variable "iommu_group" {
  description = "IOMMU group of the iGPU (pve3: 0)."
  type        = number
}

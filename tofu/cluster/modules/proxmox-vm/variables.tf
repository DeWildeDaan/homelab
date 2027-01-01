variable "name" {
  description = "VM name."
  type        = string
}

variable "node_name" {
  description = "Proxmox host the VM runs on."
  type        = string
}

variable "vm_id" {
  description = "Proxmox VM ID."
  type        = number
}

variable "mac_address" {
  description = "NIC MAC address. Talos matches the NIC by it, and the router reserves the node IP for it."
  type        = string
}

variable "iso_file_id" {
  description = "Proxmox file ID of the Talos ISO (<datastore>:iso/<file>)."
  type        = string
}

variable "datastore_id" {
  description = "Proxmox storage for the VM disks."
  type        = string
}

variable "bridge" {
  description = "Proxmox bridge for the NIC."
  type        = string
}

variable "bios" {
  description = "seabios or ovmf (an ovmf VM also gets an EFI disk)."
  type        = string

  validation {
    condition     = contains(["seabios", "ovmf"], var.bios)
    error_message = "bios must be seabios or ovmf."
  }
}

variable "machine" {
  description = "Machine type: pc (i440fx) or q35."
  type        = string

  validation {
    condition     = contains(["pc", "q35"], var.machine)
    error_message = "machine must be pc or q35."
  }
}

variable "cores" {
  description = "vCPU cores."
  type        = number
}

variable "memory_mb" {
  description = "RAM in MB (ballooning is off)."
  type        = number
}

variable "os_disk_gb" {
  description = "OS disk size in GB."
  type        = number
}

variable "data_disk_gb" {
  description = "Longhorn data disk size in GB."
  type        = number
}

variable "igpu_mapping" {
  description = "Name of the PCI resource mapping to pass through as hostpci0, or null for none."
  type        = string
  default     = null
}

variable "ip_address" {
  description = "Static IPv4 address, given to the node through cloud-init on first boot."
  type        = string
}

variable "prefix_length" {
  description = "Network prefix length."
  type        = number
}

variable "gateway" {
  description = "Default gateway."
  type        = string
}

variable "nameservers" {
  description = "DNS resolvers."
  type        = list(string)
}

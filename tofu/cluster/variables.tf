# Site-specific, no default: put it in terraform.tfvars (git-ignored, see terraform.tfvars.example).
variable "nodes" {
  description = "Talos control-plane nodes. mac needs a DHCP reservation for ip on the router: the node boots in maintenance mode with DHCP and we apply the config to its final ip."
  type = map(object({
    proxmox_node = string
    vm_id        = number
    mac          = string
    ip           = string
  }))

  validation {
    condition     = length(var.nodes) > 0
    error_message = "Define at least one node."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : can(regex("^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$", n.mac))])
    error_message = "Each node's mac must look like BC:24:11:00:00:23."
  }
  validation {
    condition     = alltrue([for n in values(var.nodes) : can(cidrhost("${n.ip}/32", 0))])
    error_message = "Each node's ip must be a valid IPv4 address."
  }
}
variable "datastore_vm" {
  description = "Proxmox storage for the OS and Longhorn disks"
  type        = string
}

variable "datastore_iso" {
  type    = string
  default = "local"
}
variable "bridge" {
  type    = string
  default = "vmbr0"
}

variable "cluster_name" {
  type    = string
  default = "homelab"
}
variable "talos_version" {
  type    = string
  default = "v1.15.0"
}
variable "vip" {
  type    = string
  default = "192.168.4.20"
}
variable "gateway" {
  type    = string
  default = "192.168.4.1"
}
variable "prefix_length" {
  type    = number
  default = 24
}
variable "nameservers" {
  type    = list(string)
  default = ["1.1.1.1", "9.9.9.9"]
}

# VM shape (section 3). bios/machine are decided by the iGPU test (section 5).
variable "bios" {
  type    = string
  default = "seabios"
}
variable "machine" {
  type    = string
  default = "pc"
}
variable "cores" {
  type    = number
  default = 4
}
variable "memory_mb" {
  type    = number
  default = 14336
}
variable "os_disk_gb" {
  type    = number
  default = 30
}
variable "data_disk_gb" {
  type    = number
  default = 64
}

# iGPU passthrough (section 5). Off until `igpu` is set; test on one node first.
variable "igpu" {
  description = "PCI facts of the Intel iGPU, from `lspci -nnv -s 00:02.0` and /sys/kernel/iommu_groups on the Proxmox host. null disables passthrough."
  type = object({
    pci_path     = optional(string, "0000:00:02.0")
    device_id    = string
    subsystem_id = string
    iommu_group  = number
  })
  default = null
}

variable "igpu_nodes" {
  description = "Keys of var.nodes that get the iGPU. Start with just c3 (the test host)."
  type        = set(string)
  default     = []

  validation {
    condition     = length(var.igpu_nodes) == 0 || var.igpu != null
    error_message = "Set var.igpu before listing igpu_nodes."
  }
}

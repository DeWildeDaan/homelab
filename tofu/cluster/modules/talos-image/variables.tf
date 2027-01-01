variable "extensions" {
  description = "Official Talos system extensions baked into the image, e.g. \"siderolabs/i915\"."
  type        = list(string)
}

variable "talos_version" {
  description = "Talos release, with the leading v (e.g. \"v1.15.0\")."
  type        = string

  validation {
    condition     = can(regex("^v[0-9]+\\.[0-9]+\\.[0-9]+$", var.talos_version))
    error_message = "talos_version must look like v1.15.0."
  }
}

variable "proxmox_nodes" {
  description = "Names of the Proxmox hosts that need the ISO."
  type        = set(string)
}

variable "datastore_id" {
  description = "Proxmox storage that holds ISO images."
  type        = string
}

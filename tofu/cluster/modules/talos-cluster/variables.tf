variable "cluster_name" {
  description = "Talos / Kubernetes cluster name."
  type        = string
}

variable "talos_version" {
  description = "Talos release, with the leading v."
  type        = string
}

variable "vip" {
  description = "Shared control-plane VIP (also the Kubernetes API endpoint)."
  type        = string
}

variable "gateway" {
  description = "Default gateway."
  type        = string
}

variable "prefix_length" {
  description = "Network prefix length of the node subnet."
  type        = number
}

variable "nameservers" {
  description = "DNS resolvers written into the machine config."
  type        = list(string)
}

variable "installer_image" {
  description = "Image Factory installer reference (machine.install.image)."
  type        = string
}

variable "cluster_patches" {
  description = "Config patches (YAML strings) applied to every control-plane node."
  type        = list(string)
}

variable "nodes" {
  description = "Control-plane nodes by name; ip is the final static address, mac selects the NIC."
  type = map(object({
    ip  = string
    mac = string
  }))
}

variable "bootstrap_node" {
  description = "Key in var.nodes of the node that runs etcd bootstrap."
  type        = string

  validation {
    condition     = length(var.bootstrap_node) > 0
    error_message = "bootstrap_node must name a node."
  }
}

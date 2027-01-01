resource "talos_machine_secrets" "this" {
  talos_version = var.talos_version
}

data "talos_machine_configuration" "controlplane" {
  cluster_name     = var.cluster_name
  machine_type     = "controlplane"
  cluster_endpoint = "https://${var.vip}:6443"
  machine_secrets  = talos_machine_secrets.this.machine_secrets
  talos_version    = var.talos_version

  config_patches = var.cluster_patches
}

resource "talos_machine_configuration_apply" "controlplane" {
  for_each = var.nodes

  node                        = each.value.ip
  client_configuration        = talos_machine_secrets.this.client_configuration
  machine_configuration_input = data.talos_machine_configuration.controlplane.machine_configuration

  config_patches = [
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "UnattendedInstallConfig"
      installer  = { image = var.installer_image }
      provisioning = {
        diskSelector = { match = "disk.dev_path == \"/dev/sda\"" }
        wipe         = false
      }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "HostnameConfig"
      hostname   = "talos-${each.key}"
      auto       = "off"
    }),
    yamlencode({
      apiVersion  = "v1alpha1"
      kind        = "ResolverConfig"
      nameservers = [for ns in var.nameservers : { address = ns }]
    }),
    yamlencode({
      machine = {
        network = {
          interfaces = [{
            deviceSelector = { hardwareAddr = lower(each.value.mac) }
            addresses      = ["${each.value.ip}/${var.prefix_length}"]
            routes         = [{ network = "0.0.0.0/0", gateway = var.gateway }]
            vip            = { ip = var.vip }
          }]
        }
      }
    }),
    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "UserVolumeConfig"
      name       = "longhorn"
      provisioning = {
        diskSelector = { match = "!system_disk" }
        minSize      = "10GiB"
      }
    }),
  ]
}

resource "talos_machine_bootstrap" "this" {
  depends_on = [talos_machine_configuration_apply.controlplane]

  node                 = var.nodes[var.bootstrap_node].ip
  client_configuration = talos_machine_secrets.this.client_configuration
}

resource "talos_cluster_kubeconfig" "this" {
  depends_on = [talos_machine_bootstrap.this]

  node                 = var.nodes[var.bootstrap_node].ip
  client_configuration = talos_machine_secrets.this.client_configuration
}

data "talos_client_configuration" "this" {
  cluster_name         = var.cluster_name
  client_configuration = talos_machine_secrets.this.client_configuration
  nodes                = [for n in var.nodes : n.ip]
  endpoints            = [for n in var.nodes : n.ip]
}

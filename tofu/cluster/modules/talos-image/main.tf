# Image Factory schematic plus one ISO per Proxmox host.
# Upgrades go through `talosctl upgrade`, not by bumping this ISO.

resource "talos_image_factory_schematic" "this" {
  schematic = yamlencode({
    customization = { systemExtensions = { officialExtensions = var.extensions } }
  })
}

resource "proxmox_download_file" "iso" {
  for_each = var.proxmox_nodes

  node_name    = each.key
  datastore_id = var.datastore_id
  content_type = "iso"
  file_name    = "talos-${var.talos_version}-${substr(talos_image_factory_schematic.this.id, 0, 8)}-nocloud-amd64.iso"
  url          = "https://factory.talos.dev/image/${talos_image_factory_schematic.this.id}/${var.talos_version}/nocloud-amd64.iso"
}

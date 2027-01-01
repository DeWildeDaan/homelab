output "schematic_id" {
  description = "Image Factory schematic ID."
  value       = talos_image_factory_schematic.this.id
}

output "installer_image" {
  description = "Installer image for UnattendedInstallConfig (nocloud flavour, matching the ISO)."
  value       = "factory.talos.dev/nocloud-installer/${talos_image_factory_schematic.this.id}:${var.talos_version}"
}

output "iso_file_ids" {
  description = "Proxmox file ID of the ISO, keyed by Proxmox host."
  value       = { for host, f in proxmox_download_file.iso : host => f.id }
}

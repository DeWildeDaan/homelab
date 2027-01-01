resource "proxmox_virtual_environment_vm" "this" {
  name      = var.name
  node_name = var.node_name
  vm_id     = var.vm_id

  bios            = var.bios
  machine         = var.machine
  scsi_hardware   = "virtio-scsi-pci"
  boot_order      = ["scsi0", "ide3"]
  on_boot         = true
  stop_on_destroy = true

  operating_system {
    type = "l26"
  }

  agent {
    enabled = true
  }

  cpu {
    cores = var.cores
    type  = "host"
  }

  memory {
    dedicated = var.memory_mb
    floating  = 0
  }

  dynamic "efi_disk" {
    for_each = var.bios == "ovmf" ? [1] : []
    content {
      datastore_id = var.datastore_id
      type         = "4m"
    }
  }

  disk { # Talos installs to /dev/sda
    datastore_id = var.datastore_id
    interface    = "scsi0"
    size         = var.os_disk_gb
    discard      = "on"
  }

  disk { # Longhorn data disk (/dev/sdb)
    datastore_id = var.datastore_id
    interface    = "scsi1"
    size         = var.data_disk_gb
    discard      = "on"
  }

  cdrom {
    file_id   = var.iso_file_id
    interface = "ide3"
  }

  dynamic "hostpci" {
    for_each = var.igpu_mapping == null ? [] : [var.igpu_mapping]
    content {
      device  = "hostpci0"
      mapping = hostpci.value
      pcie    = var.machine == "q35"
      rombar  = true
    }
  }

  # Talos' nocloud image reads this drive, so the node boots on its final static IP
  # (no DHCP reservation needed). The machine config sets the same IP permanently.
  initialization {
    datastore_id = var.datastore_id

    ip_config {
      ipv4 {
        address = "${var.ip_address}/${var.prefix_length}"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.nameservers
    }
  }

  network_device {
    bridge      = var.bridge
    mac_address = var.mac_address
    model       = "virtio"
    firewall    = false
  }
}

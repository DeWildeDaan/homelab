terraform {
  required_version = ">= 1.11.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.127"
    }
    talos = {
      source  = "siderolabs/talos"
      version = "~> 0.12"
    }
  }

  # State lives in the private homelab-state repo
  backend "local" {
    path = "../../../homelab-state/cluster/cluster.tfstate"
  }

  # source ~/.config/homelab/tofu.env
  encryption {
    state {
      enforced = true
    }
  }
}

# Auth comes from the environment, never from files in this repo:
#   PROXMOX_VE_ENDPOINT, PROXMOX_VE_API_TOKEN, and if needed PROXMOX_VE_SSH_USERNAME + PROXMOX_VE_SSH_AGENT (or _PRIVATE_KEY)
provider "proxmox" {}
provider "talos" {}

terraform {
  required_version = ">= 1.11.0"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.0"
    }
  }

  backend "local" {
    path = "../../../homelab-state/bootstrap/bootstrap.tfstate"
  }

  encryption {
    state {
      enforced = true
    }
  }
}

variable "kubeconfig_path" {
  description = "Path to the admin kubeconfig of the Talos cluster."
  type        = string
  default     = "~/.kube/talos.yaml"
}

provider "helm" {
  kubernetes = {
    config_path = pathexpand(var.kubeconfig_path)
  }
}

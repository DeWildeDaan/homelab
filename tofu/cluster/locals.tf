locals {
  # Talos system extensions (docs/talos-architecture.md 2.4).
  extensions = [
    "siderolabs/qemu-guest-agent",
    "siderolabs/iscsi-tools",
    "siderolabs/util-linux-tools",
    "siderolabs/i915",
  ]

  proxmox_nodes  = toset([for n in var.nodes : n.proxmox_node])
  bootstrap_node = sort(keys(var.nodes))[0]

  cluster_patches = [
    # Cilium replaces both kube-proxy and the default CNI: no kube-proxy, and deleting the
    # KubeFlannelCNIConfig document removes Flannel (the legacy cni/proxy keys now conflict).
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeProxyConfig", enabled = false }),
    yamlencode({ apiVersion = "v1alpha1", kind = "KubeFlannelCNIConfig", "$patch" = "delete" }),

    yamlencode({
      apiVersion = "v1alpha1"
      kind       = "KubeNodeConfig"
      taints     = { "node-role.kubernetes.io/control-plane" = { "$patch" = "delete" } }
    }),
  ]
}

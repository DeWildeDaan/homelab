# Installed once, then never touched by tofu again: ArgoCD takes over these same releases
# from the full definitions in gitops/ (docs/talos-architecture.md 8.1).
# ignore_changes = all keeps a later `tofu apply` from fighting ArgoCD.

resource "helm_release" "cilium" {
  name       = "cilium"
  namespace  = "kube-system"
  repository = "https://helm.cilium.io"
  chart      = "cilium"
  version    = "1.20.6"
  values     = [file("${path.module}/values/cilium.yaml")]
  timeout    = 600

  lifecycle { ignore_changes = all }
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.20.14"
  values           = [file("${path.module}/values/argocd.yaml")]
  timeout          = 600

  depends_on = [helm_release.cilium]

  lifecycle { ignore_changes = all }
}

resource "helm_release" "root" {
  name       = "root"
  namespace  = "argocd"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-apps"
  version    = "2.0.10"
  values     = [file("${path.module}/values/root.yaml")]
  timeout    = 300

  depends_on = [helm_release.argocd]
}

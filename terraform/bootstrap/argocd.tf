resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true

  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argo-cd"
  version    = "10.20.4"

  values = [yamlencode({
    configs = {
      params = {
        "server.insecure" = true
      }
    }
    dex = {
      enabled = false
    }
  })]
}
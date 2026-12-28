# The charts are public, so they are pulled anonymously. A registry token would expire
# after 12 hours, change on every plan and be stored in the Terraform state.
resource "helm_release" "karpenter_crd" {
  name       = "karpenter-crd"
  namespace  = local.karpenter_namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter-crd"
  version    = var.karpenter_version

  depends_on = [module.eks]
}

resource "helm_release" "karpenter" {
  name       = "karpenter"
  namespace  = local.karpenter_namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = var.karpenter_version
  skip_crds  = true
  wait       = true
  timeout    = 600

  values = [
    yamlencode({
      serviceAccount = {
        name = local.karpenter_service_account
      }
      nodeSelector = {
        "karpenter.sh/controller" = "true"
      }
      dnsPolicy = "Default"
      controller = {
        # The system nodes enforce an IMDS hop limit of 1, so the region cannot be read from IMDS
        env = [
          {
            name  = "AWS_REGION"
            value = var.region
          },
        ]
        resources = {
          requests = {
            cpu    = "250m"
            memory = "512Mi"
          }
          limits = {
            memory = "1Gi"
          }
        }
      }
      settings = {
        clusterName       = module.eks.cluster_name
        clusterEndpoint   = module.eks.cluster_endpoint
        interruptionQueue = module.karpenter.queue_name
        featureGates      = var.karpenter_feature_gates
      }
    })
  ]

  # Pod Identity credentials are injected at pod creation, so the association must exist first
  depends_on = [
    helm_release.karpenter_crd,
    module.karpenter,
  ]
}

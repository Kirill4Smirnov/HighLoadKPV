terraform {
  required_version = "~> 1.13.0"
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "2.17.0"
    }
  }
  backend "s3" {}
}

provider "helm" {
  kubernetes {
    config_path    = pathexpand(var.kubeconfig)
    config_context = var.kube_context
  }
}

locals {
  istio_repository = "https://istio-release.storage.googleapis.com/charts"
  istio_version    = "1.32.1"
  istio_chart_dir  = var.istio_chart_dir == null ? null : abspath(pathexpand(var.istio_chart_dir))
}

resource "helm_release" "istio_base" {
  name             = "istio-base"
  repository       = local.istio_chart_dir == null ? local.istio_repository : null
  chart            = local.istio_chart_dir == null ? "base" : "${local.istio_chart_dir}/base"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
}

resource "helm_release" "istiod" {
  name       = "istiod"
  repository = local.istio_chart_dir == null ? local.istio_repository : null
  chart      = local.istio_chart_dir == null ? "istiod" : "${local.istio_chart_dir}/istio-control/istio-discovery"
  version    = local.istio_version
  namespace  = helm_release.istio_base.namespace
  values     = [file("${path.module}/istiod-values-${var.environment}.yaml")]
  wait       = true

  depends_on = [helm_release.istio_base]
}

resource "helm_release" "gateway" {
  name             = "ingress-gateway"
  repository       = local.istio_chart_dir == null ? local.istio_repository : null
  chart            = local.istio_chart_dir == null ? "gateway" : "${local.istio_chart_dir}/gateway"
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  values = [
    file("${path.module}/gateway-values-${var.environment}.yaml"),
    yamlencode({ service = {
      type           = var.gateway_service_type
      loadBalancerIP = var.gateway_public_ip == null ? "" : var.gateway_public_ip
    } })
  ]
  wait = true

  lifecycle {
    precondition {
      condition     = var.gateway_service_type != "LoadBalancer" || var.gateway_public_ip != null
      error_message = "Set TF_VAR_gateway_public_ip from infra/terraform output gateway_ip."
    }
  }

  depends_on = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  count            = var.monitoring_enabled ? 1 : 0
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "82.0.0"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file("${path.module}/${var.monitoring_values_file}")]
  timeout          = 900
  wait             = true
}

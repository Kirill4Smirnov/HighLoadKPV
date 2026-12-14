variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Use dev or prod chart settings."
  }
}

variable "kubeconfig" {
  type = string
}

variable "kube_context" {
  type = string
}

variable "monitoring_values_file" {
  type = string
  validation {
    condition     = contains(["monitoring-values-dev.yaml", "monitoring-values-prod.yaml"], var.monitoring_values_file)
    error_message = "Use the checked-in monitoring values."
  }
}

variable "gateway_public_ip" {
  type    = string
  default = null
}

variable "monitoring_enabled" {
  type    = bool
  default = true
}

variable "istio_chart_dir" {
  description = "Optional path to manifests/charts of the pinned official Istio bundle."
  type        = string
  default     = null
}

variable "gateway_service_type" {
  type    = string
  default = "LoadBalancer"
  validation {
    condition     = contains(["LoadBalancer", "NodePort"], var.gateway_service_type)
    error_message = "Use LoadBalancer in cloud or NodePort behind the DR balancer."
  }
}

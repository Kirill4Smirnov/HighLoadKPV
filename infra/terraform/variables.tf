variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Use dev or prod."
  }
}

variable "folder_id" {
  description = "Yandex Cloud folder ID. Set TF_VAR_folder_id."
  type        = string
}

variable "subnets" {
  type = map(string)
}

variable "kubernetes_version" {
  type = string
}

variable "nodes" {
  type = object({
    per_zone = number
    cores    = number
    memory   = number
    disk_gb  = number
  })
}

variable "admin_cidrs" {
  description = "Sources allowed to reach the Kubernetes API. Supply real CIDRs before apply."
  type        = list(string)
}

variable "edge_egress_cidrs" {
  description = "Fixed public NAT IPs of PoPs allowed to publish to Kafka."
  type        = list(string)
  default     = []
}

variable "dr_egress_cidrs" {
  description = "Fixed public NAT IPs of the Novosibirsk logical subscriber."
  type        = list(string)
  default     = []
}

variable "postgres" {
  type = object({
    class   = string
    disk_gb = number
  })
}

variable "kafka" {
  type = object({
    class      = string
    disk_gb    = number
    per_zone   = number
    partitions = number
    replicas   = number
    min_insync = number
  })
}

variable "clickhouse" {
  type = object({
    class   = string
    disk_gb = number
    shards  = number
  })
}

variable "database_passwords" {
  description = "Supply from the deployment secret store. State is private because some provider resources retain passwords."
  type = object({
    postgres_owner       = string
    postgres_replication = string
    clickhouse_admin     = string
    kafka_producer       = string
    kafka_consumer       = string
  })
  sensitive = true
}

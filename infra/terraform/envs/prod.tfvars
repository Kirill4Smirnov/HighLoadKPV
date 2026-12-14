environment        = "prod"
kubernetes_version = "1.35"
subnets = {
  ru-central1-a = "10.40.0.0/24"
  ru-central1-d = "10.40.1.0/24"
  ru-central1-f = "10.40.2.0/24"
}
admin_cidrs       = ["192.0.2.10/32"] # Replace all documentation IPs.
edge_egress_cidrs = ["192.0.2.20/32"]
dr_egress_cidrs   = ["192.0.2.30/32"]
nodes             = { per_zone = 2, cores = 16, memory = 64, disk_gb = 96 }
postgres          = { class = "s3-c8-m32", disk_gb = 128 }
kafka             = { class = "s3-c8-m32", disk_gb = 5120, per_zone = 2, partitions = 96, replicas = 3, min_insync = 2 }
clickhouse        = { class = "s3-c8-m32", disk_gb = 8192, shards = 16 }

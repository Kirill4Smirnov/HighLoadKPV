environment        = "dev"
kubernetes_version = "1.35"
subnets            = { ru-central1-d = "10.30.0.0/24" }
admin_cidrs        = ["192.0.2.10/32"] # Replace with the real administrator CIDR.
nodes              = { per_zone = 1, cores = 4, memory = 16, disk_gb = 64 }
postgres           = { class = "s3-c2-m8", disk_gb = 32 }
kafka              = { class = "s3-c2-m8", disk_gb = 32, per_zone = 1, partitions = 3, replicas = 1, min_insync = 1 }
clickhouse         = { class = "s3-c2-m8", disk_gb = 32, shards = 1 }

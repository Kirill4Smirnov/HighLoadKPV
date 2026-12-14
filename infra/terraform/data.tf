resource "yandex_mdb_postgresql_cluster" "control" {
  name                = "${local.name}-control"
  environment         = local.prod ? "PRODUCTION" : "PRESTABLE"
  network_id          = yandex_vpc_network.cdn.id
  security_group_ids  = [yandex_vpc_security_group.data["postgres"].id]
  deletion_protection = local.prod

  config {
    version = "16"
    resources {
      resource_preset_id = var.postgres.class
      disk_type_id       = "network-ssd"
      disk_size          = var.postgres.disk_gb
    }
    pooler_config {
      pooling_mode = "SESSION"
    }
  }

  dynamic "host" {
    for_each = yandex_vpc_subnet.zone
    content {
      zone             = host.key
      subnet_id        = host.value.id
      assign_public_ip = local.prod
    }
  }

  lifecycle {
    precondition {
      condition     = !local.prod || length(var.dr_egress_cidrs) > 0
      error_message = "Prod requires a fixed egress CIDR for the Novosibirsk subscriber."
    }
  }
}

resource "yandex_mdb_postgresql_user" "owner" {
  cluster_id = yandex_mdb_postgresql_cluster.control.id
  name       = "cdn_owner"
  password   = var.database_passwords.postgres_owner
}

resource "yandex_mdb_postgresql_database" "cdn" {
  cluster_id = yandex_mdb_postgresql_cluster.control.id
  name       = "cdn"
  owner      = yandex_mdb_postgresql_user.owner.name
}

resource "yandex_mdb_postgresql_user" "replication" {
  count      = local.prod ? 1 : 0
  cluster_id = yandex_mdb_postgresql_cluster.control.id
  name       = "cdn_replication"
  password   = var.database_passwords.postgres_replication
  grants     = ["mdb_replication"]
  permission {
    database_name = yandex_mdb_postgresql_database.cdn.name
  }
}

resource "yandex_mdb_kafka_cluster" "logs" {
  name                = "${local.name}-logs"
  environment         = local.prod ? "PRODUCTION" : "PRESTABLE"
  network_id          = yandex_vpc_network.cdn.id
  subnet_ids          = [for z in local.zones : yandex_vpc_subnet.zone[z].id]
  security_group_ids  = [yandex_vpc_security_group.data["kafka"].id]
  deletion_protection = local.prod

  config {
    version          = "3.9"
    zones            = local.zones
    brokers_count    = var.kafka.per_zone
    assign_public_ip = local.prod
    kafka {
      resources {
        resource_preset_id = var.kafka.class
        disk_type_id       = "network-ssd"
        disk_size          = var.kafka.disk_gb
      }
    }
  }

  lifecycle {
    precondition {
      condition     = !local.prod || length(var.edge_egress_cidrs) > 0
      error_message = "Prod requires fixed egress CIDRs for the edge producers."
    }
  }
}

resource "yandex_mdb_kafka_topic" "requests" {
  cluster_id         = yandex_mdb_kafka_cluster.logs.id
  name               = "request-batches.v1"
  partitions         = var.kafka.partitions
  replication_factor = var.kafka.replicas
  topic_config {
    cleanup_policy      = "CLEANUP_POLICY_DELETE"
    retention_ms        = 86400000
    min_insync_replicas = var.kafka.min_insync
  }
}

resource "yandex_mdb_kafka_user" "producer" {
  cluster_id = yandex_mdb_kafka_cluster.logs.id
  name       = "edge-producer"
  password   = var.database_passwords.kafka_producer
  permission {
    topic_name = yandex_mdb_kafka_topic.requests.name
    role       = "ACCESS_ROLE_PRODUCER"
  }
}

resource "yandex_mdb_kafka_user" "consumer" {
  cluster_id = yandex_mdb_kafka_cluster.logs.id
  name       = "stats-worker"
  password   = var.database_passwords.kafka_consumer
  permission {
    topic_name = yandex_mdb_kafka_topic.requests.name
    role       = "ACCESS_ROLE_CONSUMER"
  }
}

locals {
  clickhouse_hosts = flatten([
    for i in range(var.clickhouse.shards) : [
      for z in local.zones : { zone = z, shard = format("shard-%02d", i + 1) }
    ]
  ])
}

resource "yandex_mdb_clickhouse_cluster_v2" "analytics" {
  name                = "${local.name}-analytics"
  environment         = local.prod ? "PRODUCTION" : "PRESTABLE"
  network_id          = yandex_vpc_network.cdn.id
  security_group_ids  = [yandex_vpc_security_group.data["clickhouse"].id]
  deletion_protection = local.prod
  version             = "25.8"
  sql_user_management = true
  admin_password      = var.database_passwords.clickhouse_admin

  clickhouse = {
    resources = {
      resource_preset_id = var.clickhouse.class
      disk_type_id       = "network-ssd"
      disk_size          = var.clickhouse.disk_gb
    }
  }

  zookeeper = local.prod ? {
    resources = {
      resource_preset_id = "s3-c2-m8"
      disk_type_id       = "network-ssd"
      disk_size          = 50
    }
  } : null

  shards = { for i in range(var.clickhouse.shards) : format("shard-%02d", i + 1) => {} }

  hosts = merge(
    {
      for h in local.clickhouse_hosts : "${h.shard}-${h.zone}" => {
        type       = "CLICKHOUSE"
        zone       = h.zone
        subnet_id  = yandex_vpc_subnet.zone[h.zone].id
        shard_name = h.shard
      }
    },
    {
      for z in local.prod ? local.zones : [] : "coordinator-${z}" => {
        type      = "ZOOKEEPER"
        zone      = z
        subnet_id = yandex_vpc_subnet.zone[z].id
      }
    }
  )

  timeouts = {
    create = "3h"
    update = "3h"
  }
}

resource "yandex_mdb_clickhouse_database" "cdn" {
  cluster_id = yandex_mdb_clickhouse_cluster_v2.analytics.id
  name       = "cdn"
}

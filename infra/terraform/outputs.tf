output "gateway_ip" {
  value = yandex_vpc_address.gateway.external_ipv4_address[0].address
}

output "cluster_id" {
  value = yandex_kubernetes_cluster.cdn.id
}

output "postgres_endpoint" {
  value = "c-${yandex_mdb_postgresql_cluster.control.id}.rw.mdb.yandexcloud.net:6432"
}

output "clickhouse_hosts" {
  value = { for h in yandex_mdb_clickhouse_cluster_v2.analytics.hosts : h.fqdn => h.shard_name if h.type == "CLICKHOUSE" }
}

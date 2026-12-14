resource "yandex_iam_service_account" "cluster" {
  name = "${local.name}-cluster"
}

resource "yandex_iam_service_account" "nodes" {
  name = "${local.name}-nodes"
}

resource "yandex_resourcemanager_folder_iam_member" "cluster" {
  for_each  = toset(["k8s.clusters.agent", "vpc.publicAdmin", "load-balancer.admin"])
  folder_id = var.folder_id
  role      = each.key
  member    = "serviceAccount:${yandex_iam_service_account.cluster.id}"
}

resource "yandex_resourcemanager_folder_iam_member" "nodes" {
  folder_id = var.folder_id
  role      = "container-registry.images.puller"
  member    = "serviceAccount:${yandex_iam_service_account.nodes.id}"
}

resource "yandex_kubernetes_cluster" "cdn" {
  name                    = local.name
  network_id              = yandex_vpc_network.cdn.id
  service_account_id      = yandex_iam_service_account.cluster.id
  node_service_account_id = yandex_iam_service_account.nodes.id
  cluster_ipv4_range      = local.pod_cidr
  service_ipv4_range      = local.service_cidr
  release_channel         = "REGULAR"

  master {
    version            = var.kubernetes_version
    public_ip          = true
    security_group_ids = [yandex_vpc_security_group.kubernetes.id]

    dynamic "zonal" {
      for_each = local.prod ? [] : local.zones
      content {
        zone      = zonal.value
        subnet_id = yandex_vpc_subnet.zone[zonal.value].id
      }
    }

    dynamic "regional" {
      for_each = local.prod ? ["ru-central1"] : []
      content {
        region = regional.value
        dynamic "location" {
          for_each = local.zones
          content {
            zone      = location.value
            subnet_id = yandex_vpc_subnet.zone[location.value].id
          }
        }
      }
    }
  }

  depends_on = [yandex_resourcemanager_folder_iam_member.cluster, yandex_resourcemanager_folder_iam_member.nodes]
}

resource "yandex_kubernetes_node_group" "zone" {
  for_each   = yandex_vpc_subnet.zone
  cluster_id = yandex_kubernetes_cluster.cdn.id
  name       = "${local.name}-${each.key}"
  version    = var.kubernetes_version

  allocation_policy {
    location {
      zone = each.key
    }
  }

  instance_template {
    platform_id = "standard-v3"
    resources {
      cores         = var.nodes.cores
      core_fraction = 100
      memory        = var.nodes.memory
    }
    boot_disk {
      type = "network-ssd"
      size = var.nodes.disk_gb
    }
    network_interface {
      nat                = false
      subnet_ids         = [each.value.id]
      security_group_ids = [yandex_vpc_security_group.kubernetes.id]
    }
  }

  scale_policy {
    fixed_scale {
      size = var.nodes.per_zone
    }
  }

  deploy_policy {
    max_expansion   = 1
    max_unavailable = 0
  }
}

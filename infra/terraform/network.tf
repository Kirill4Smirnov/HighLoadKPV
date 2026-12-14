locals {
  name         = "highload-cdn-${var.environment}"
  prod         = var.environment == "prod"
  zones        = sort(keys(var.subnets))
  pod_cidr     = local.prod ? "10.112.0.0/16" : "10.113.0.0/16"
  service_cidr = local.prod ? "10.116.0.0/16" : "10.117.0.0/16"
  subnet_cidrs = concat(values(var.subnets), [local.pod_cidr, local.service_cidr])
}

resource "yandex_vpc_network" "cdn" {
  name = local.name
}

resource "yandex_vpc_gateway" "nat" {
  name = "${local.name}-nat"
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "egress" {
  name       = "${local.name}-egress"
  network_id = yandex_vpc_network.cdn.id
  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}

resource "yandex_vpc_subnet" "zone" {
  for_each       = var.subnets
  name           = "${local.name}-${each.key}"
  zone           = each.key
  network_id     = yandex_vpc_network.cdn.id
  v4_cidr_blocks = [each.value]
  route_table_id = yandex_vpc_route_table.egress.id
}

resource "yandex_vpc_address" "gateway" {
  name = "${local.name}-ingress"
  external_ipv4_address {
    zone_id = local.zones[0]
  }
}

resource "yandex_vpc_security_group" "kubernetes" {
  name       = "${local.name}-k8s"
  network_id = yandex_vpc_network.cdn.id

  ingress {
    description       = "Control plane and node traffic"
    protocol          = "ANY"
    predefined_target = "self_security_group"
  }

  ingress {
    description    = "Overlay and private cluster CIDRs"
    protocol       = "ANY"
    v4_cidr_blocks = local.subnet_cidrs
  }

  ingress {
    description    = "Kubernetes API from administrator networks"
    protocol       = "TCP"
    port           = 443
    v4_cidr_blocks = var.admin_cidrs
  }

  ingress {
    description    = "Yandex NLB forwards TCP 443 to gateway NodePort"
    protocol       = "TCP"
    port           = 30443
    v4_cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description       = "Yandex NLB health checks"
    protocol          = "TCP"
    predefined_target = "loadbalancer_healthchecks"
    from_port         = 0
    to_port           = 65535
  }

  egress {
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_security_group" "data" {
  for_each   = { postgres = 6432, kafka = 9091, clickhouse = 9440 }
  name       = "${local.name}-${each.key}"
  network_id = yandex_vpc_network.cdn.id
  ingress {
    description       = "Managed cluster replication"
    protocol          = "ANY"
    predefined_target = "self_security_group"
  }
  ingress {
    description    = "Application clients and allowlisted external sources"
    protocol       = "TCP"
    port           = each.value
    v4_cidr_blocks = concat(local.subnet_cidrs, each.key == "kafka" ? var.edge_egress_cidrs : each.key == "postgres" ? var.dr_egress_cidrs : [])
  }
  egress {
    protocol       = "ANY"
    v4_cidr_blocks = local.subnet_cidrs
  }
}

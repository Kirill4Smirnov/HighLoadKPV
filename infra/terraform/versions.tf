terraform {
  required_version = "~> 1.13.0"
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "0.265.0"
    }
  }
  backend "s3" {}
}

provider "yandex" {
  folder_id = var.folder_id
}

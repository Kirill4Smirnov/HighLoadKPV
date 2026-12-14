bucket                      = "highload-cdn-state-replace-me"
key                         = "prod/terraform.tfstate"
region                      = "ru-central1"
endpoints                   = { s3 = "https://storage.yandexcloud.net" }
use_lockfile                = true
skip_region_validation      = true
skip_credentials_validation = true
skip_requesting_account_id   = true
skip_s3_checksum             = true

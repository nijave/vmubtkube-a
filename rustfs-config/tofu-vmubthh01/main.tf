terraform {
  required_version = ">= 1.11.0"

  backend "kubernetes" {
    secret_suffix     = "rustfs-vmubthh01-config"
    namespace         = "rustfs"
    in_cluster_config = true
  }

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
    minio = {
      source = "aminueza/minio"
      # 3.38.x uses madmin-go v3; 3.39+ (madmin-go v4) serializes an
      # insecureTLS field on replication remote targets that RustFS 1.1.0
      # rejects as unknown. Keep this pin until RustFS accepts it.
      version = "~> 3.38.6"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

provider "kubernetes" {}

# rustfs on vmubthh01 serves MinIO's admin API over HTTPS behind nginx, so this
# provider manages its buckets, policies and users. Root keys arrive as
# MINIO_USER / MINIO_PASSWORD from Secret rustfs/rustfs-vmubthh01-root
# (synced from Bitwarden via ExternalSecret; see reconcile.yaml).
provider "minio" {
  minio_server = "vmubthh01.s.nickv.me"
  minio_ssl    = true
  minio_region = "us-east-1"
}

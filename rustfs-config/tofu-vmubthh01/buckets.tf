locals {
  # Buckets on vmubthh01 currently accessed with the shared root keys.
  # When a bucket migrates to per-app credentials in consumers.tf, move its
  # name out of this set with a `moved {}` block from
  # minio_s3_bucket.bucket["<name>"] to minio_s3_bucket.consumer["<name>"].
  buckets = toset([
    "cnpg-default",
    "cnpg-immich",
    "cnpg-weknora",
    "cnpg-woodpecker",
    "logs",
    "volsync",
    "volsync-cross-seed",
    "volsync-deluge",
    "volsync-immich",
    "volsync-jellyfin",
    "volsync-mumble",
    "volsync-papra",
    "volsync-postgres-immich",
    "volsync-prowlarr",
    "volsync-radarr",
    "volsync-rtorrent",
    "volsync-sabnzbd",
    "volsync-sonarr",
    "volsync-vikunja",
    "volsync-weknora",
    "volsync-weknora-valkey",
  ])
}

# force_destroy stays false: removing a bucket that still holds objects fails
# the apply instead of deleting off-site backups.
resource "minio_s3_bucket" "bucket" {
  for_each = local.buckets
  bucket   = each.key
}

locals {
  # Kept separate from local.buckets in buckets.tf so adding a brand-new bucket
  # to local.buckets creates it normally instead of trying to import a
  # non-existent remote bucket. Once the first reconcile imports these into
  # state, the import blocks below become no-ops and this file can be deleted
  # (along with its entry in rustfs-config/kustomization.yaml).
  imported_buckets = toset([
    "cnpg-default",
    "cnpg-immich",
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
  ])
}

import {
  for_each = local.imported_buckets
  to       = minio_s3_bucket.bucket[each.key]
  id       = each.key
}

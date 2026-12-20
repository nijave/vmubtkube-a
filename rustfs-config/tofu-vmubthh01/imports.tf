locals {
  # Intersected with local.buckets below so:
  # - adding a brand-new bucket to local.buckets creates it normally instead of
  #   trying to import a non-existent remote bucket; and
  # - migrating a bucket to consumers.tf (with a moved {} block) or removing an
  #   unused bucket from local.buckets never fails with "Configuration for
  #   import target does not exist" if this file has not been retired yet.
  # Once the first reconcile imports these into state, the import blocks below
  # become no-ops and this file can be deleted (along with its entry in
  # templates/tofu-configmaps.yaml of the rustfs-config Helm chart).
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
  for_each = setintersection(local.buckets, local.imported_buckets)
  to       = minio_s3_bucket.bucket[each.key]
  id       = each.key
}

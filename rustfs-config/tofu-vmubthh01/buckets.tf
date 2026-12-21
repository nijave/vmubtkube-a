locals {
  # Buckets on vmubthh01 currently accessed with the shared root keys.
  # When a bucket migrates to per-app credentials in consumers.tf, move its
  # name out of this set with a `moved {}` block from
  # minio_s3_bucket.bucket["<name>"] to minio_s3_bucket.consumer["<name>"].
  buckets = toset([])
}

# force_destroy stays false: removing a bucket that still holds objects fails
# the apply instead of deleting off-site backups.
resource "minio_s3_bucket" "bucket" {
  for_each = local.buckets
  bucket   = each.key
}

# The legacy "volsync" bucket (old per-namespace VolSync backups) is retired
# from management. Its contents have been emptied and it is no longer in
# local.buckets, so OpenTofu no longer manages the remote bucket.
# OpenTofu `removed` blocks cannot target a single for_each instance ("from"
# must not include instance keys), so forgetting just this instance takes a
# one-time, in-cluster
#   tofu state rm 'minio_s3_bucket.bucket["volsync"]'
# before this config is applied. Without that step the reconcile apply
# deletes the now-empty bucket instead of leaving it unmanaged.

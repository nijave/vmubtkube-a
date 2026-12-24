locals {
  # Single bucket list rendered from rustfs-config/values.yaml (buckets.json).
  # Key is the bucket name; optional replicate/targetLifecycle fields come from
  # the values file. Every declared bucket is managed here; sleep users stay
  # in sleep-analyzer.tf.
  declared_buckets   = jsondecode(file("${path.module}/buckets.json"))
  replicated_buckets = { for name, cfg in local.declared_buckets : name => cfg if try(cfg.replicate, false) }
}

# force_destroy stays false, as for every consumer bucket.
resource "minio_s3_bucket" "managed" {
  for_each = local.declared_buckets
  bucket   = each.key
}

resource "minio_s3_bucket_versioning" "managed" {
  for_each = local.replicated_buckets
  bucket   = minio_s3_bucket.managed[each.key].bucket

  versioning_configuration {
    status = "Enabled"
  }
}

resource "minio_s3_bucket_lifecycle" "managed" {
  for_each = local.declared_buckets
  bucket   = minio_s3_bucket.managed[each.key].bucket

  rule {
    id = "abort-unfinished-uploads"
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  dynamic "rule" {
    for_each = contains(keys(local.replicated_buckets), each.key) ? [1] : []
    content {
      id = "expire-noncurrent-versions"
      noncurrent_version_expiration {
        noncurrent_days = 7
      }
      expiration {
        expired_object_delete_marker = true
      }
    }
  }
}

# Existing cluster buckets and lifecycle resources keep their state across the
# move from sleep-analyzer.tf; these blocks must accompany every resource below.
moved {
  from = minio_s3_bucket.sleep["sleep-recordings"]
  to   = minio_s3_bucket.managed["sleep-recordings"]
}
moved {
  from = minio_s3_bucket.sleep["sleep-private"]
  to   = minio_s3_bucket.managed["sleep-private"]
}
moved {
  from = minio_s3_bucket.sleep["sleep-results"]
  to   = minio_s3_bucket.managed["sleep-results"]
}
moved {
  from = minio_s3_bucket_lifecycle.sleep["sleep-recordings"]
  to   = minio_s3_bucket_lifecycle.managed["sleep-recordings"]
}
moved {
  from = minio_s3_bucket_lifecycle.sleep["sleep-private"]
  to   = minio_s3_bucket_lifecycle.managed["sleep-private"]
}
moved {
  from = minio_s3_bucket_lifecycle.sleep["sleep-results"]
  to   = minio_s3_bucket_lifecycle.managed["sleep-results"]
}

locals {
  declared_buckets   = jsondecode(file("${path.module}/buckets.json"))
  replicated_buckets = { for name, cfg in local.declared_buckets : name => cfg if try(cfg.replicate, false) }

  target_rules = {
    for name, cfg in local.replicated_buckets : name => concat(
      [{
        id                    = "abort-unfinished-uploads"
        prefix                = null
        abort_days            = 1
        expiration_days       = null
        noncurrent_days       = null
        delete_marker_cleanup = false
      }],
      flatten([
        for r in try(cfg.targetLifecycle, []) : [
          {
            id                    = "expire-${trimsuffix(replace(r.prefix, "/", "-"), "-")}"
            prefix                = r.prefix
            abort_days            = null
            expiration_days       = r.expirationDays
            noncurrent_days       = try(r.noncurrentDays, null)
            delete_marker_cleanup = false
          },
          {
            id                    = "cleanup-${trimsuffix(replace(r.prefix, "/", "-"), "-")}"
            prefix                = r.prefix
            abort_days            = null
            expiration_days       = null
            noncurrent_days       = null
            delete_marker_cleanup = true
          },
        ]
      ])
    )
  }
}

# force_destroy stays false: removing a bucket that still holds objects fails
# the apply instead of deleting off-site backups.
resource "minio_s3_bucket" "replicated" {
  for_each = local.replicated_buckets
  bucket   = each.key
}

resource "minio_s3_bucket_versioning" "replicated" {
  for_each = local.replicated_buckets
  bucket   = minio_s3_bucket.replicated[each.key].bucket

  versioning_configuration {
    status = "Enabled"
  }
}

resource "minio_s3_bucket_lifecycle" "replicated" {
  for_each = minio_s3_bucket.replicated
  bucket   = each.value.bucket

  dynamic "rule" {
    for_each = local.target_rules[each.key]
    content {
      id = rule.value.id

      dynamic "filter" {
        for_each = rule.value.prefix == null ? [] : [rule.value.prefix]
        content {
          prefix = filter.value
        }
      }

      dynamic "abort_incomplete_multipart_upload" {
        for_each = rule.value.abort_days == null ? [] : [rule.value.abort_days]
        content {
          days_after_initiation = abort_incomplete_multipart_upload.value
        }
      }

      dynamic "expiration" {
        for_each = (
          rule.value.delete_marker_cleanup || rule.value.expiration_days != null
        ) ? [1] : []
        content {
          expired_object_delete_marker = rule.value.delete_marker_cleanup ? true : null
          days                         = rule.value.delete_marker_cleanup ? null : rule.value.expiration_days
        }
      }

      dynamic "noncurrent_version_expiration" {
        for_each = rule.value.noncurrent_days == null ? [] : [rule.value.noncurrent_days]
        content {
          noncurrent_days = noncurrent_version_expiration.value
        }
      }
    }
  }
}

resource "random_password" "replication_target" {
  count   = length(local.replicated_buckets) > 0 ? 1 : 0
  length  = 40
  special = false
}

resource "minio_iam_user" "replication_target" {
  count  = length(local.replicated_buckets) > 0 ? 1 : 0
  name   = "replication-target"
  secret = random_password.replication_target[0].result
}

resource "minio_iam_policy" "replication_target" {
  count = length(local.replicated_buckets) > 0 ? 1 : 0
  name  = "consumer-replication-target"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "s3:ListBucket",
          "s3:ListBucketVersions",
          "s3:ListBucketMultipartUploads",
          "s3:GetBucketLocation",
          "s3:GetBucketVersioning",
          "s3:GetBucketObjectLockConfiguration",
          "s3:GetEncryptionConfiguration",
          "s3:GetReplicationConfiguration",
        ]
        Resource = [for b in minio_s3_bucket.replicated : "arn:aws:s3:::${b.bucket}"]
      },
      {
        Effect = "Allow"
        Action = [
          "s3:GetObject",
          "s3:GetObjectVersion",
          "s3:GetObjectVersionTagging",
          "s3:PutObject",
          "s3:ReplicateObject",
          "s3:ReplicateDelete",
          "s3:ReplicateTags",
          "s3:AbortMultipartUpload",
          "s3:ListMultipartUploadParts",
          "s3:DeleteObject",
          "s3:DeleteObjectVersion",
          "s3:PutObjectRetention",
          "s3:PutObjectLegalHold",
          "s3:PutBucketObjectLockConfiguration",
        ]
        Resource = [for b in minio_s3_bucket.replicated : "arn:aws:s3:::${b.bucket}/*"]
      },
    ]
  })
}

resource "minio_iam_user_policy_attachment" "replication_target" {
  count       = length(local.replicated_buckets) > 0 ? 1 : 0
  user_name   = minio_iam_user.replication_target[0].id
  policy_name = minio_iam_policy.replication_target[0].id
}

resource "kubernetes_secret_v1" "replication_target" {
  count = length(local.replicated_buckets) > 0 ? 1 : 0

  metadata {
    name      = "s3-replication-target"
    namespace = "rustfs"
    labels = {
      "app.kubernetes.io/managed-by" = "rustfs-config"
    }
  }

  data = {
    AWS_ACCESS_KEY_ID     = minio_iam_user.replication_target[0].name
    AWS_SECRET_ACCESS_KEY = random_password.replication_target[0].result
    AWS_ENDPOINT_URL      = "https://vmubthh01.s.nickv.me"
    AWS_REGION            = "us-east-1"
  }

  depends_on = [
    minio_s3_bucket_versioning.replicated,
    minio_iam_user_policy_attachment.replication_target,
  ]
}

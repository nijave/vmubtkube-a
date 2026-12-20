# sleep-analyzer (health/sleep, plan 4b): two buckets shared by three users.
# local.consumers in consumers.tf gives one user one bucket with readwrite or
# readonly rights; these users share buckets and have rights per prefix, so
# they are declared here with the same resources and the same Secret shape.
#
#   sleep-capture  the capture box: read and write sleep-recordings, delete
#                  under snapshots/ only
#   sleep-worker   read sleep-recordings, write there under manifests/ only
#                  (reruns); every object right on sleep-results
#   sleep-stager   the three stagers: read and write sleep-results, no delete
#   sleep-model    read and write sleep-private/models/ (the Muse app model,
#                  spec section 10). The model-upload play of the Ansible
#                  repository puts the model there, and the ensemble stager
#                  reads it at start: one key for both, no upload user. The
#                  write actions include abort-multipart-upload, so a file the
#                  play copies in parts can be replaced; no delete right is
#                  needed, because a put overwrites an object.
#   sleep-web      the cluster web service: read-only sleep-results
#
# sleep-capture also lists and reads sleep-results: the box's dashboard serves
# the night pages from there (spec sections 7.2 and 8). It writes nothing there.
#
# Only the root key deletes under raw/ of sleep-recordings: once the box has
# deleted a recording, raw/ holds the only copy. No lifecycle rule expires
# anything; the one rule per bucket aborts multipart uploads that never
# finished.
#
# Secret s3-<user> goes to namespace sleep-analyzer, whose Role gives the
# reconciler write access to the three names only (README.md, "A consumer with
# a shape of its own"). The buckets are fixed in the clients' own settings, so
# the Secrets carry no BUCKET field.
locals {
  sleep_namespace = "sleep-analyzer"
  sleep_buckets   = toset(["sleep-recordings", "sleep-results", "sleep-private"])

  sleep_recordings = "arn:aws:s3:::${minio_s3_bucket.sleep["sleep-recordings"].bucket}"
  sleep_results    = "arn:aws:s3:::${minio_s3_bucket.sleep["sleep-results"].bucket}"
  sleep_private    = "arn:aws:s3:::${minio_s3_bucket.sleep["sleep-private"].bucket}"
  sleep_list       = ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
  sleep_write      = ["s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]

  sleep_users = {
    sleep-capture = [
      { Effect = "Allow", Action = local.sleep_list, Resource = [local.sleep_recordings, local.sleep_results] },
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = ["${local.sleep_results}/*"] },
      { Effect = "Allow", Action = concat(["s3:GetObject"], local.sleep_write), Resource = ["${local.sleep_recordings}/*"] },
      { Effect = "Allow", Action = ["s3:DeleteObject"], Resource = ["${local.sleep_recordings}/snapshots/*"] },
    ]
    sleep-worker = [
      { Effect = "Allow", Action = local.sleep_list, Resource = [local.sleep_recordings, local.sleep_results] },
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = ["${local.sleep_recordings}/*"] },
      { Effect = "Allow", Action = local.sleep_write, Resource = ["${local.sleep_recordings}/manifests/*"] },
      { Effect = "Allow", Action = concat(["s3:GetObject", "s3:DeleteObject"], local.sleep_write), Resource = ["${local.sleep_results}/*"] },
    ]
    sleep-stager = [
      { Effect = "Allow", Action = local.sleep_list, Resource = [local.sleep_results] },
      { Effect = "Allow", Action = concat(["s3:GetObject"], local.sleep_write), Resource = ["${local.sleep_results}/*"] },
    ]
    sleep-model = [
      { Effect = "Allow", Action = local.sleep_list, Resource = [local.sleep_private] },
      { Effect = "Allow", Action = concat(["s3:GetObject"], local.sleep_write), Resource = ["${local.sleep_private}/models/*"] },
    ]
    sleep-web = [
      { Effect = "Allow", Action = local.sleep_list, Resource = [local.sleep_results] },
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = ["${local.sleep_results}/*"] },
    ]
  }
}

# force_destroy stays false, as for every consumer bucket.
resource "minio_s3_bucket" "sleep" {
  for_each = local.sleep_buckets
  bucket   = each.key
}

resource "minio_s3_bucket_lifecycle" "sleep" {
  for_each = minio_s3_bucket.sleep
  bucket   = each.value.bucket

  rule {
    id = "abort-unfinished-uploads"
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "minio_iam_policy" "sleep" {
  for_each = local.sleep_users
  name     = "consumer-${each.key}"
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = each.value
  })
}

resource "random_password" "sleep" {
  for_each = local.sleep_users
  length   = 40
  special  = false
}

resource "minio_iam_user" "sleep" {
  for_each = local.sleep_users
  name     = each.key
  secret   = random_password.sleep[each.key].result
}

resource "minio_iam_user_policy_attachment" "sleep" {
  for_each    = local.sleep_users
  user_name   = minio_iam_user.sleep[each.key].id
  policy_name = minio_iam_policy.sleep[each.key].id
}

resource "kubernetes_secret_v1" "sleep" {
  for_each = local.sleep_users
  metadata {
    name      = "s3-${each.key}"
    namespace = local.sleep_namespace
    labels = {
      "app.kubernetes.io/managed-by" = "rustfs-config"
    }
  }
  data = {
    AWS_ACCESS_KEY_ID     = minio_iam_user.sleep[each.key].name
    AWS_SECRET_ACCESS_KEY = random_password.sleep[each.key].result
    AWS_ENDPOINT_URL      = "https://s3.k8s.somemissing.info"
    AWS_REGION            = "us-east-1"
  }
}

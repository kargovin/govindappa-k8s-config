resource "cloudflare_r2_bucket" "backups" {
  account_id = var.cloudflare_account_id
  name       = var.bucket_name
  location   = "apac"
}

resource "cloudflare_r2_bucket_lifecycle" "backups" {
  account_id  = var.cloudflare_account_id
  bucket_name = cloudflare_r2_bucket.backups.name

  rules = [{
    id         = "expire-backups"
    enabled    = true
    conditions = { prefix = "" }
    delete_objects_transition = {
      condition = { type = "Age", max_age = var.retention_days * 86400 }
    }
    abort_multipart_uploads_transition = {
      condition = { type = "Age", max_age = 86400 }
    }
  }]
}

data "cloudflare_account_api_token_permission_groups_list" "all" {
  account_id = var.cloudflare_account_id
}

locals {
  # Grouped: a name can appear under more than one scope.
  permission_groups = {
    for g in data.cloudflare_account_api_token_permission_groups_list.all.result : g.name => g.id...
  }
  bucket_resource = jsonencode({
    "com.cloudflare.edge.r2.bucket.${var.cloudflare_account_id}_default_${cloudflare_r2_bucket.backups.name}" = "*"
  })
}

# The CronJob's token: objects in this bucket only, and only from the node.
resource "cloudflare_account_token" "writer" {
  account_id = var.cloudflare_account_id
  name       = "scrapeflow-backup-writer"

  policies = [{
    effect            = "allow"
    permission_groups = [{ id = local.permission_groups["Workers R2 Storage Bucket Item Write"][0] }]
    resources         = local.bucket_resource
  }]

  condition = {
    request_ip = { in = [for ip in var.writer_ips : "${ip}/32"] }
  }
}

# Read-only, from anywhere: fetching a backup on your own machine. The dumps are age-encrypted, so
# this token alone reads nothing.
resource "cloudflare_account_token" "reader" {
  account_id = var.cloudflare_account_id
  name       = "scrapeflow-backup-reader"

  policies = [{
    effect            = "allow"
    permission_groups = [{ id = local.permission_groups["Workers R2 Storage Bucket Item Read"][0] }]
    resources         = local.bucket_resource
  }]
}

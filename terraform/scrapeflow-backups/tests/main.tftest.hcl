# Offline: `tofu test` with the Cloudflare provider mocked (no token, no API calls).
mock_provider "cloudflare" {
  mock_data "cloudflare_account_api_token_permission_groups_list" {
    defaults = {
      result = [
        { id = "write-id", name = "Workers R2 Storage Bucket Item Write", category = "developer_platform", is_selectable = true, scopes = ["com.cloudflare.edge.r2.bucket"] },
        { id = "read-id", name = "Workers R2 Storage Bucket Item Read", category = "developer_platform", is_selectable = true, scopes = ["com.cloudflare.edge.r2.bucket"] },
        { id = "read-id-2", name = "Workers R2 Storage Bucket Item Read", category = "developer_platform", is_selectable = true, scopes = ["com.cloudflare.api.account"] },
      ]
    }
  }
  mock_resource "cloudflare_account_token" {
    defaults = { id = "token-id", value = "token-value" }
  }
}

variables {
  cloudflare_api_token  = "unused"
  cloudflare_account_id = "acct"
  age_recipient         = "age1example"
  writer_ips            = ["139.99.121.44"]
}

run "tokens_scoped_to_the_bucket" {
  command = apply

  assert {
    condition     = jsondecode(cloudflare_account_token.writer.policies[0].resources) == { "com.cloudflare.edge.r2.bucket.acct_default_scrapeflow-backups" = "*" }
    error_message = "writer token is not scoped to the one bucket"
  }
  assert {
    condition     = cloudflare_account_token.writer.policies[0].permission_groups[0].id == "write-id"
    error_message = "writer token has the wrong permission group"
  }
  assert {
    condition     = cloudflare_account_token.reader.policies[0].permission_groups[0].id == "read-id"
    error_message = "reader token has the wrong permission group"
  }
  assert {
    condition     = tolist(cloudflare_account_token.writer.condition.request_ip.in) == tolist(["139.99.121.44/32"])
    error_message = "writer token is not limited to the node"
  }
  assert {
    condition     = cloudflare_account_token.reader.condition == null
    error_message = "reader token should work from anywhere"
  }
  assert {
    condition     = output.r2_secret_access_key == sha256("token-value") && output.r2_access_key_id == "token-id"
    error_message = "S3 credentials are not id + sha256(value)"
  }
  assert {
    condition     = output.r2_endpoint == "https://acct.r2.cloudflarestorage.com"
    error_message = "wrong endpoint"
  }
  assert {
    condition     = cloudflare_r2_bucket_lifecycle.backups.rules[0].delete_objects_transition.condition.max_age == 2592000
    error_message = "retention is not 30 days"
  }
}

run "rejects_a_non_age_recipient" {
  command = plan
  variables {
    age_recipient = "ssh-ed25519 AAAA"
  }
  expect_failures = [var.age_recipient]
}

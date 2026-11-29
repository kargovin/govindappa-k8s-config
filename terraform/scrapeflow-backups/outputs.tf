# Written to the Secret `scrapeflow-backup-credentials` by tofu-controller (writeOutputsToSecret).
# R2's S3 credentials for an API token: access key id = token id, secret = SHA-256 of the value.
output "age_recipient" {
  value = var.age_recipient
}

output "r2_endpoint" {
  value = "https://${var.cloudflare_account_id}.r2.cloudflarestorage.com"
}

output "r2_access_key_id" {
  value = cloudflare_account_token.writer.id
}

output "r2_secret_access_key" {
  value     = sha256(cloudflare_account_token.writer.value)
  sensitive = true
}

output "r2_reader_access_key_id" {
  value = cloudflare_account_token.reader.id
}

output "r2_reader_secret_access_key" {
  value     = sha256(cloudflare_account_token.reader.value)
  sensitive = true
}

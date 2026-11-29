# From the bootstrap Secret `scrapeflow-backup-tofu` (README → Postgres backups).
variable "cloudflare_api_token" {
  type      = string
  sensitive = true
}

variable "cloudflare_account_id" {
  type = string
}

# From the Terraform object.
variable "age_recipient" {
  description = "age public key the backups are encrypted to; the private key never enters the cluster."
  type        = string

  validation {
    condition     = startswith(var.age_recipient, "age1")
    error_message = "age_recipient must be an age public key (age1…)."
  }
}

variable "writer_ips" {
  description = "Addresses the backup job uploads from (the node's egress IPs)."
  type        = list(string)
}

variable "bucket_name" {
  type    = string
  default = "scrapeflow-backups"
}

variable "retention_days" {
  type    = number
  default = 30
}

# The project's email integration. The API cannot create one: add it once in the project's
# Integrations page (README → Alerts).
data "healthchecksio_channel" "email" {
  kind = "email"

  lifecycle {
    postcondition {
      condition     = self.id != null
      error_message = "The Healthchecks project has no Email integration: add one under the project's Integrations (README → Alerts)."
    }
  }
}

# Dead man's switch for the nightly backup: /start, then /<exit code>. Down when a night fails or
# no success arrives by 04:30 UTC.
resource "healthchecksio_check" "backup" {
  name     = "scrapeflow-postgres-backup"
  desc     = "CronJob scrapeflow-postgres-backup (02:30 UTC). Down: a night failed (the ping body is the log's tail) or never ran."
  tags     = ["scrapeflow"]
  schedule = "30 2 * * *"
  timezone = "UTC"
  grace    = 7200
  methods  = "POST"
  channels = [data.healthchecksio_channel.email.id]
}

# Flux failures: Alerts POST errors to /fail and successes to the plain URL. Silence is never a
# failure here (365 d timeout, the maximum).
resource "healthchecksio_check" "flux" {
  name     = "scrapeflow-flux"
  desc     = "Flux reconciles (Alerts in namespace scrapeflow). Down: something failed to apply; up again on the next success."
  tags     = ["scrapeflow"]
  timeout  = 31536000
  grace    = 60
  methods  = "POST"
  channels = [data.healthchecksio_channel.email.id]
}

resource "kubernetes_secret_v1" "backup_ping" {
  metadata {
    name      = "scrapeflow-backup-healthcheck"
    namespace = var.namespace
  }
  data = { "ping-url" = healthchecksio_check.backup.ping_url }
}

# A Flux Provider reads its URL from the Secret's `address` key, so one Secret per URL.
resource "kubernetes_secret_v1" "flux_fail" {
  metadata {
    name      = "flux-alert-fail"
    namespace = var.namespace
  }
  data = { address = "${healthchecksio_check.flux.ping_url}/fail" }
}

resource "kubernetes_secret_v1" "flux_ok" {
  metadata {
    name      = "flux-alert-ok"
    namespace = var.namespace
  }
  data = { address = healthchecksio_check.flux.ping_url }
}

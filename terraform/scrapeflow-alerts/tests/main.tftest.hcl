# Offline: `tofu test` with both providers mocked.
mock_provider "healthchecksio" {
  mock_data "healthchecksio_channel" {
    defaults = { id = "11111111-2222-3333-4444-555555555555" }
  }
  mock_resource "healthchecksio_check" {
    defaults = { ping_url = "https://hc-ping.com/uuid" }
  }
}
mock_provider "kubernetes" {}

variables {
  healthchecksio_api_key = "unused"
}

run "wiring" {
  command = apply

  assert {
    condition     = healthchecksio_check.backup.schedule == "30 2 * * *" && healthchecksio_check.backup.timezone == "UTC"
    error_message = "backup check is not on the CronJob's schedule"
  }
  assert {
    condition     = tolist(healthchecksio_check.backup.channels) == tolist(["11111111-2222-3333-4444-555555555555"]) && tolist(healthchecksio_check.flux.channels) == tolist(["11111111-2222-3333-4444-555555555555"])
    error_message = "checks do not notify by email"
  }
  assert {
    condition     = kubernetes_secret_v1.backup_ping.data["ping-url"] == "https://hc-ping.com/uuid"
    error_message = "backup ping secret is wrong"
  }
  assert {
    condition     = kubernetes_secret_v1.flux_fail.data["address"] == "https://hc-ping.com/uuid/fail" && kubernetes_secret_v1.flux_ok.data["address"] == "https://hc-ping.com/uuid"
    error_message = "flux provider addresses are wrong"
  }
  assert {
    condition     = alltrue([for s in [kubernetes_secret_v1.backup_ping, kubernetes_secret_v1.flux_fail, kubernetes_secret_v1.flux_ok] : s.metadata[0].namespace == "scrapeflow"])
    error_message = "secrets must be in scrapeflow (the runner's namespace)"
  }
}

run "no_email_integration" {
  command = plan
  override_data {
    target = data.healthchecksio_channel.email
    values = { id = null }
  }
  expect_failures = [data.healthchecksio_channel.email]
}

# From the bootstrap Secret `scrapeflow-alerts-tofu` (README → Alerts).
variable "healthchecksio_api_key" {
  type      = string
  sensitive = true
}

variable "namespace" {
  type    = string
  default = "scrapeflow"
}

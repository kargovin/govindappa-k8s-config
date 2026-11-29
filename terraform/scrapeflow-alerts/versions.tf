terraform {
  required_version = ">= 1.12"

  required_providers {
    healthchecksio = {
      source  = "kristofferahl/healthchecksio"
      version = "~> 2.3"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.6"
    }
  }
}

provider "healthchecksio" {
  api_key = var.healthchecksio_api_key
}

# In-cluster: the tf-runner service account, which may write Secrets in its own namespace only.
provider "kubernetes" {}

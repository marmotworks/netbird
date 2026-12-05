# Terraform providers resolved via public Terraform Registry:
# - netbirdio/netbird (latest: 0.0.11)
# - hashicorp/aws (latest: 6.75.0)
terraform {
  required_version = ">= 1.10.0"

  required_providers {
    netbird = {
      source  = "registry.terraform.io/netbirdio/netbird"
      version = "~> 0.0.11"
    }
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

# Authentication:
# - NetBird PAT is read from NB_PAT environment variable (never commit tokens).
# - AWS credentials are read from standard AWS SDK/CLI profile chain.
provider "netbird" {
  management_url = var.netbird_management_url
}

provider "aws" {
  region = var.aws_region
}

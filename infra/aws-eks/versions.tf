terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Local state on purpose: this cluster lives for one session and is destroyed the same day
  # (docs/decisions.md #18). A long-lived environment would use an S3 backend with locking.
}

provider "aws" {
  region  = var.region
  profile = var.aws_profile

  # Hard stop if the profile points at any other account (a work account, say).
  allowed_account_ids = [var.aws_account_id]

  default_tags {
    tags = {
      Project   = "self-service-infra-platform"
      ManagedBy = "terraform"
      Stack     = "aws-eks"
    }
  }
}

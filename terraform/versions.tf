terraform {
  required_version = ">= 1.9"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Configure a remote backend before real use, e.g.:
  # backend "s3" {
  #   bucket       = "<your-state-bucket>"
  #   key          = "eks-llm-platform/terraform.tfstate"
  #   region       = "<region>"
  #   use_lockfile = true
  # }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = var.tags
  }
}

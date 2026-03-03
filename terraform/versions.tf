terraform {
  required_version = ">= 1.7.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }

  backend "s3" {
    # Configure via -backend-config flags or a backend.hcl file
    # Example:
    #   bucket = "my-tfstate-bucket"
    #   key    = "cross-region-migration/terraform.tfstate"
    #   region = "eu-west-1"
    #   encrypt = true
  }
}

provider "aws" {
  region = var.target_region

  default_tags {
    tags = {
      Project     = var.project_name
      Environment = var.environment
      ManagedBy   = "Terraform"
      MigratedFrom = var.source_region
    }
  }
}

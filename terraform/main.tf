# ==============================================================================
# main.tf — AWS Cross-Region Migration Networking
# Rebuilds the VPC, subnets, route tables, and security group tiers in the
# target region from Terraform. All other resources (EC2, RDS) are migrated
# by the numbered shell scripts and reference the outputs of this module.
# ==============================================================================

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = length(var.availability_zones) > 0 ? var.availability_zones : data.aws_availability_zones.available.names

  # Use only as many AZs as we have subnet CIDR blocks for
  effective_azs = slice(local.azs, 0, min(
    length(var.public_subnet_cidrs),
    length(var.private_subnet_cidrs),
    length(var.db_subnet_cidrs)
  ))
}

# ==============================================================================
# VPC
# ==============================================================================
module "vpc" {
  source = "./modules/vpc"

  project_name              = var.project_name
  environment               = var.environment
  vpc_cidr                  = var.vpc_cidr
  public_subnet_cidrs       = [for i, cidr in var.public_subnet_cidrs : cidr if i < length(local.effective_azs)]
  private_subnet_cidrs      = [for i, cidr in var.private_subnet_cidrs : cidr if i < length(local.effective_azs)]
  db_subnet_cidrs           = [for i, cidr in var.db_subnet_cidrs : cidr if i < length(local.effective_azs)]
  availability_zones        = local.effective_azs
  enable_nat_gateway_per_az = var.enable_nat_gateway_per_az
}

# ==============================================================================
# Security Groups
# ==============================================================================
module "security_groups" {
  source = "./modules/security-groups"

  project_name     = var.project_name
  environment      = var.environment
  vpc_id           = module.vpc.vpc_id
  management_cidr  = var.management_cidr
  db_port_mysql    = var.db_port_mysql
  db_port_postgres = var.db_port_postgres
}

variable "project_name" {
  description = "Project name — used in resource naming and tags"
  type        = string
  default     = "cross-region-migration"
}

variable "environment" {
  description = "Deployment environment (staging, production)"
  type        = string
  default     = "production"

  validation {
    condition     = contains(["staging", "production"], var.environment)
    error_message = "Environment must be 'staging' or 'production'."
  }
}

variable "source_region" {
  description = "AWS region being migrated FROM"
  type        = string
  default     = "us-east-1"
}

variable "target_region" {
  description = "AWS region being migrated TO"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the target VPC (should match source VPC CIDR)"
  type        = string
  default     = "10.0.0.0/16"
}

variable "public_subnet_cidrs" {
  description = "CIDR blocks for public subnets (one per AZ)"
  type        = list(string)
  default     = ["10.0.1.0/24", "10.0.2.0/24"]
}

variable "private_subnet_cidrs" {
  description = "CIDR blocks for private (app) subnets (one per AZ)"
  type        = list(string)
  default     = ["10.0.10.0/24", "10.0.11.0/24"]
}

variable "db_subnet_cidrs" {
  description = "CIDR blocks for database subnets (one per AZ)"
  type        = list(string)
  default     = ["10.0.20.0/24", "10.0.21.0/24"]
}

variable "availability_zones" {
  description = "Availability zones in target region to deploy subnets into"
  type        = list(string)
  # Default to empty — populated automatically from data source in main.tf
  default     = []
}

variable "enable_nat_gateway_per_az" {
  description = "Create one NAT Gateway per AZ (HA). Set false for staging to reduce cost."
  type        = bool
  default     = true
}

variable "management_cidr" {
  description = "CIDR block allowed SSH access to bastion host"
  type        = string
  default     = "10.0.0.0/8"

  validation {
    condition     = can(cidrhost(var.management_cidr, 0))
    error_message = "management_cidr must be a valid CIDR block."
  }
}

variable "db_port_mysql" {
  description = "MySQL port (default 3306)"
  type        = number
  default     = 3306
}

variable "db_port_postgres" {
  description = "PostgreSQL port (default 5432)"
  type        = number
  default     = 5432
}

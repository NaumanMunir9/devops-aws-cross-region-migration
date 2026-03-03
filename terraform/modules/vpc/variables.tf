variable "project_name" {
  description = "Project name for resource naming"
  type        = string
}

variable "environment" {
  description = "Environment (staging / production)"
  type        = string
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC"
  type        = string
}

variable "public_subnet_cidrs" {
  description = "List of CIDRs for public subnets"
  type        = list(string)
}

variable "private_subnet_cidrs" {
  description = "List of CIDRs for private (app) subnets"
  type        = list(string)
}

variable "db_subnet_cidrs" {
  description = "List of CIDRs for database subnets"
  type        = list(string)
}

variable "availability_zones" {
  description = "Availability zones to place subnets into"
  type        = list(string)
}

variable "enable_nat_gateway_per_az" {
  description = "Create one NAT Gateway per AZ (HA) vs a single shared NAT Gateway"
  type        = bool
  default     = true
}

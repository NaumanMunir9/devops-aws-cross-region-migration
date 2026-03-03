variable "project_name" {
  description = "Project name for resource naming"
  type        = string
}

variable "environment" {
  description = "Environment (staging / production)"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID in which to create security groups"
  type        = string
}

variable "management_cidr" {
  description = "CIDR allowed SSH access to bastion host"
  type        = string
}

variable "db_port_mysql" {
  description = "MySQL port"
  type        = number
  default     = 3306
}

variable "db_port_postgres" {
  description = "PostgreSQL port"
  type        = number
  default     = 5432
}

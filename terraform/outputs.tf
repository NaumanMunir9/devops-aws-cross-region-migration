output "vpc_id" {
  description = "ID of the target VPC"
  value       = module.vpc.vpc_id
}

output "public_subnet_ids" {
  description = "IDs of public subnets (for ALB placement)"
  value       = module.vpc.public_subnet_ids
}

output "private_subnet_ids" {
  description = "IDs of private (app-tier) subnets (for EC2 placement)"
  value       = module.vpc.private_subnet_ids
}

output "db_subnet_ids" {
  description = "IDs of database subnets (for RDS subnet group)"
  value       = module.vpc.db_subnet_ids
}

output "nat_gateway_ips" {
  description = "Elastic IPs of NAT Gateways (whitelist at destination for outbound traffic)"
  value       = module.vpc.nat_gateway_ips
}

output "sg_web_id" {
  description = "Security Group ID for the web/ALB tier (ports 80, 443)"
  value       = module.security_groups.sg_web_id
}

output "sg_app_id" {
  description = "Security Group ID for the application tier (port 8080 from web tier)"
  value       = module.security_groups.sg_app_id
}

output "sg_db_id" {
  description = "Security Group ID for the database tier (MySQL/PostgreSQL from app tier)"
  value       = module.security_groups.sg_db_id
}

output "sg_bastion_id" {
  description = "Security Group ID for bastion host (SSH from management CIDR)"
  value       = module.security_groups.sg_bastion_id
}

output "summary" {
  description = "Summary of created resources — copy these IDs into config/instance-mapping.json"
  value = {
    vpc_id           = module.vpc.vpc_id
    private_subnets  = module.vpc.private_subnet_ids
    public_subnets   = module.vpc.public_subnet_ids
    db_subnets       = module.vpc.db_subnet_ids
    sg_web           = module.security_groups.sg_web_id
    sg_app           = module.security_groups.sg_app_id
    sg_db            = module.security_groups.sg_db_id
  }
}

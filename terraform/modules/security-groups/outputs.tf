output "sg_web_id" {
  description = "Security Group ID for web/ALB tier"
  value       = aws_security_group.web.id
}

output "sg_app_id" {
  description = "Security Group ID for app/EC2 tier"
  value       = aws_security_group.app.id
}

output "sg_db_id" {
  description = "Security Group ID for database tier"
  value       = aws_security_group.db.id
}

output "sg_bastion_id" {
  description = "Security Group ID for bastion host"
  value       = aws_security_group.bastion.id
}

# What the deploy job (ADR-0006) needs to know about this session's platform. The deploy
# role can read /shipsafe/* but has no EC2 or Terraform-state access, so the platform
# publishes these itself. They are destroyed with the platform, like everything here.

resource "aws_ssm_parameter" "private_subnet_ids" {
  #checkov:skip=CKV2_AWS_34:Subnet IDs are not secret; encrypting them protects nothing.
  name        = "/shipsafe/platform/private-subnet-ids"
  description = "Private subnets for the one-off migration task (written by infra/platform)."
  type        = "StringList"
  value       = join(",", [for s in aws_subnet.private : s.id])
}

resource "aws_ssm_parameter" "migrate_security_group_id" {
  #checkov:skip=CKV2_AWS_34:A security group ID is not secret; encrypting it protects nothing.
  name        = "/shipsafe/platform/migrate-security-group-id"
  description = "Security group for the one-off migration task (written by infra/platform)."
  type        = "String"
  value       = aws_security_group.migrate.id
}

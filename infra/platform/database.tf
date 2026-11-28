# Ephemeral PostgreSQL (ADR-0005, decision 1): created and destroyed with the platform.
# The master password is generated and kept by RDS in Secrets Manager; only the
# migration task can read it. The application signs in with IAM tokens (decision 2).

resource "aws_db_subnet_group" "main" {
  name       = local.name
  subnet_ids = [for s in aws_subnet.private : s.id]

  tags = { Name = local.name }
}

resource "aws_db_parameter_group" "postgres" {
  name   = "${local.name}-postgres${var.db_engine_version}"
  family = "postgres${var.db_engine_version}"

  # Reject any connection that is not TLS (the default from PostgreSQL 15 on RDS,
  # set explicitly so it is visible and cannot drift).
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
}

resource "aws_db_instance" "main" {
  #checkov:skip=CKV_AWS_157:Single-AZ by design (ADR-0005); Multi-AZ doubles the cost of a demo database.
  #checkov:skip=CKV_AWS_293:Deletion protection would block the end-of-session destroy (ADR-0004).
  #checkov:skip=CKV_AWS_133:No automated backups: the database is rebuilt from migrations every session (ADR-0005); production would keep 7+ days with PITR.
  #checkov:skip=CKV_AWS_118:Enhanced Monitoring needs a monitoring role and adds cost; observability is M6.
  #checkov:skip=CKV_AWS_353:Performance Insights is not needed for a demo workload; revisit in M6.
  #checkov:skip=CKV_AWS_129:Exporting logs creates an RDS-owned log group that Terraform would not destroy; logging is designed in M6.
  #checkov:skip=CKV2_AWS_30:Query logging is part of M6 observability.
  identifier     = local.name
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  allocated_storage = 20
  storage_type      = "gp3"
  storage_encrypted = true # AWS-managed aws/rds key

  db_name                             = "shipsafe"
  username                            = "shipsafe_admin"
  manage_master_user_password         = true # RDS generates it and stores it in Secrets Manager
  iam_database_authentication_enabled = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.postgres.name
  publicly_accessible    = false
  multi_az               = false
  ca_cert_identifier     = "rds-ca-rsa2048-g1"

  backup_retention_period    = 0
  skip_final_snapshot        = true
  delete_automated_backups   = true
  deletion_protection        = false
  auto_minor_version_upgrade = true
  apply_immediately          = true
  copy_tags_to_snapshot      = true

  tags = { Name = local.name }
}

locals {
  db_master_secret_arn = aws_db_instance.main.master_user_secret[0].secret_arn

  # IAM resource for "may sign in to this database as shipsafe_app".
  db_app_user_arn = "arn:aws:rds-db:${var.region}:${data.aws_caller_identity.current.account_id}:dbuser:${aws_db_instance.main.resource_id}/shipsafe_app"

  # Environment shared by the API and the worker.
  app_environment = [
    { name = "QUEUE_BACKEND", value = "sqs" },
    { name = "QUEUE_URL", value = aws_sqs_queue.jobs.url },
    { name = "DB_BACKEND", value = "postgres" },
    { name = "DB_HOST", value = aws_db_instance.main.address },
    { name = "DB_PORT", value = tostring(aws_db_instance.main.port) },
    { name = "DB_NAME", value = "shipsafe" },
    { name = "DB_USER", value = "shipsafe_app" },
    { name = "DB_AUTH", value = "iam" },
    { name = "DB_SSLMODE", value = "verify-full" },
    { name = "DB_SSLROOTCERT", value = "/app/certs/rds-ca-eu-west-2-bundle.pem" },
    { name = "AWS_REGION", value = var.region },
    { name = "LOG_LEVEL", value = "INFO" },
  ]

  # Same hardening for every container.
  container_hardening = {
    user                   = "10001:10001"
    readonlyRootFilesystem = true
    linuxParameters        = { capabilities = { drop = ["ALL"] } }
  }
}

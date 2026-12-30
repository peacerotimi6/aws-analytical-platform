# Phase 7: managed PostgreSQL on RDS, private, encrypted, backed up, and
# watched. Optional and separate from phases 1-6, like the dashboard.
#
# Decisions:
# - Private subnets only, no public endpoint. Only the VPC can reach port
#   5432, and only over TLS (rds.force_ssl).
# - RDS generates the master password and keeps it in Secrets Manager
#   (manage_master_user_password), so it never appears in Terraform state,
#   code or CI logs. IAM database authentication is on for app roles.
# - Encrypted at rest with the platform KMS key: storage, snapshots,
#   Performance Insights and the master secret.
# - Automated backups with point-in-time recovery. A Lambda (backup_check.tf)
#   checks every 6 hours that backups are actually happening, and
#   scripts/restore-test.sh proves they restore.

resource "aws_db_subnet_group" "this" {
  name       = local.db_id
  subnet_ids = local.platform.private_subnet_ids
}

resource "aws_security_group" "db" {
  name        = "${local.db_id}-db"
  description = "Postgres: reachable from inside the VPC only"
  vpc_id      = local.platform.vpc_id
  # No egress rules: the database never starts connections.
}

resource "aws_vpc_security_group_ingress_rule" "db_from_vpc" {
  security_group_id = aws_security_group.db.id
  cidr_ipv4         = data.aws_vpc.platform.cidr_block
  from_port         = 5432
  to_port           = 5432
  ip_protocol       = "tcp"
  description       = "Postgres from workloads in the platform VPC (EKS pods, Fargate tasks)"
}

resource "aws_db_parameter_group" "this" {
  name   = local.db_id
  family = "postgres17"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  # Log slow queries (over 1s) and every DDL statement, for troubleshooting
  # and an audit trail of schema changes.
  parameter {
    name  = "log_min_duration_statement"
    value = "1000"
  }

  parameter {
    name  = "log_statement"
    value = "ddl"
  }

  parameter {
    name  = "log_connections"
    value = "1"
  }
}

resource "aws_db_instance" "this" {
  identifier     = local.db_id
  engine         = "postgres"
  engine_version = "17"
  instance_class = var.instance_class

  db_name  = "analytics"
  username = "platform_admin"

  manage_master_user_password   = true
  master_user_secret_kms_key_id = local.platform.kms_key_arn

  iam_database_authentication_enabled = true

  allocated_storage     = var.allocated_storage_gb
  max_allocated_storage = var.max_allocated_storage_gb
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = local.platform.kms_key_arn

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false
  multi_az               = var.multi_az

  # Backups: daily snapshot in a quiet window plus continuous transaction
  # logs, so any second in the retention window can be restored.
  backup_retention_period  = var.backup_retention_days
  backup_window            = "02:00-03:00"
  maintenance_window       = "sun:03:30-sun:04:30"
  copy_tags_to_snapshot    = true
  delete_automated_backups = var.skip_final_snapshot

  auto_minor_version_upgrade = true
  apply_immediately          = false

  deletion_protection       = var.deletion_protection
  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${local.db_id}-final"

  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  performance_insights_enabled          = true
  performance_insights_kms_key_id       = local.platform.kms_key_arn
  performance_insights_retention_period = 7 # free tier
}

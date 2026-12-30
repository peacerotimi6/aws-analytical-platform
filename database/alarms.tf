# Alerts for backups and database health, sent to one SNS topic.
#
# The topic has its own small KMS key because CloudWatch alarms cannot
# publish to a topic encrypted with the AWS-managed aws/sns key. About
# $1/month while it exists.

data "aws_iam_policy_document" "alerts_key" {
  statement {
    sid       = "AccountRootFullAccess"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"]
    }
  }

  statement {
    sid       = "CloudWatchAlarmsPublish"
    actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_kms_key" "alerts" {
  description             = "${local.db_id} alert topic"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy                  = data.aws_iam_policy_document.alerts_key.json
}

resource "aws_sns_topic" "alerts" {
  name              = "${local.db_id}-alerts"
  kms_master_key_id = aws_kms_key.alerts.arn
}

resource "aws_sns_topic_subscription" "email" {
  count     = var.alert_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

locals {
  db_dimensions = { DBInstanceIdentifier = aws_db_instance.this.identifier }
  alarm_actions = [aws_sns_topic.alerts.arn]
}

# -- backups (fed by the Lambda) --------------------------------------------

resource "aws_cloudwatch_metric_alarm" "backup_age" {
  alarm_name          = "${local.db_id}-backup-too-old"
  alarm_description   = "Newest automated snapshot is older than ${var.max_backup_age_hours}h, or none exists. Check the backup window and retention."
  namespace           = local.metric_namespace
  metric_name         = "BackupAgeHours"
  dimensions          = local.db_dimensions
  statistic           = "Maximum"
  period              = 21600 # matches the 6-hourly schedule
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = var.max_backup_age_hours
  treat_missing_data  = "breaching" # no data = no snapshot = page
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "restore_lag" {
  alarm_name          = "${local.db_id}-pitr-lagging"
  alarm_description   = "Latest restorable time is more than ${var.max_restore_lag_minutes} minutes behind: point-in-time recovery would lose data."
  namespace           = local.metric_namespace
  metric_name         = "RestoreLagMinutes"
  dimensions          = local.db_dimensions
  statistic           = "Maximum"
  period              = 21600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = var.max_restore_lag_minutes
  treat_missing_data  = "breaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "backup_check_errors" {
  alarm_name          = "${local.backup_check}-failing"
  alarm_description   = "The backup check Lambda itself is failing, so backups are unwatched."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.backup_check.function_name }
  statistic           = "Sum"
  period              = 21600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

# -- database health ---------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "cpu" {
  alarm_name          = "${local.db_id}-cpu-high"
  alarm_description   = "CPU above 80% for 15 minutes. Check Performance Insights for the top queries."
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  dimensions          = local.db_dimensions
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  comparison_operator = "GreaterThanThreshold"
  threshold           = 80
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "storage" {
  alarm_name          = "${local.db_id}-storage-low"
  alarm_description   = "Less than 2 GiB free. Storage autoscaling should kick in; if this stays, the ceiling has been reached."
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = local.db_dimensions
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 2
  comparison_operator = "LessThanThreshold"
  threshold           = 2147483648
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "connections" {
  alarm_name          = "${local.db_id}-connections-high"
  alarm_description   = "Connections near the db.t4g.micro limit (~80). Look for a connection leak or add a pooler."
  namespace           = "AWS/RDS"
  metric_name         = "DatabaseConnections"
  dimensions          = local.db_dimensions
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 65
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

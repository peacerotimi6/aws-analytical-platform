# A scheduled Lambda that checks backups are really happening, and the
# alarms it feeds. Runs outside the VPC: it only calls the RDS and CloudWatch
# APIs, never the database itself, so it needs no NAT or network access.

locals {
  backup_check     = "${local.db_id}-backup-check"
  metric_namespace = "${var.name}/Backups"
}

data "archive_file" "backup_check" {
  type        = "zip"
  source_file = "${path.module}/lambda/backup_check.py"
  output_path = "${path.module}/.build/backup_check.zip"
}

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "backup_check" {
  name               = local.backup_check
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

# Least privilege: describe this one database and its snapshots, write
# metrics to one namespace, write its own logs and traces. Nothing else.
data "aws_iam_policy_document" "backup_check" {
  statement {
    sid       = "DescribeThisDatabase"
    actions   = ["rds:DescribeDBInstances", "rds:DescribeDBSnapshots"]
    resources = [aws_db_instance.this.arn]
  }

  statement {
    sid       = "DescribeItsSnapshots"
    actions   = ["rds:DescribeDBSnapshots"]
    resources = ["arn:${local.partition}:rds:${var.region}:${local.account_id}:snapshot:rds:${local.db_id}-*"]
  }

  statement {
    sid       = "PutBackupMetrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"] # PutMetricData has no resource ARN; scoped by namespace below
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = [local.metric_namespace]
    }
  }

  statement {
    sid       = "OwnLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.backup_check.arn}:*"]
  }

  statement {
    sid       = "Tracing"
    actions   = ["xray:PutTraceSegments", "xray:PutTelemetryRecords"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "backup_check" {
  name   = "backup-check"
  role   = aws_iam_role.backup_check.id
  policy = data.aws_iam_policy_document.backup_check.json
}

resource "aws_cloudwatch_log_group" "backup_check" {
  name              = "/aws/lambda/${local.backup_check}"
  retention_in_days = 14
}

resource "aws_lambda_function" "backup_check" {
  function_name    = local.backup_check
  description      = "Publishes backup age and restore lag for ${local.db_id}"
  role             = aws_iam_role.backup_check.arn
  runtime          = "python3.13"
  architectures    = ["arm64"]
  handler          = "backup_check.handler"
  filename         = data.archive_file.backup_check.output_path
  source_code_hash = data.archive_file.backup_check.output_base64sha256
  timeout          = 30
  memory_size      = 128

  environment {
    variables = {
      DB_INSTANCE_ID   = aws_db_instance.this.identifier
      METRIC_NAMESPACE = local.metric_namespace
    }
  }

  tracing_config {
    mode = "Active"
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.backup_check.name
  }

  depends_on = [aws_iam_role_policy.backup_check]
}

resource "aws_cloudwatch_event_rule" "backup_check" {
  name                = local.backup_check
  description         = "Run the backup check every 6 hours"
  schedule_expression = "rate(6 hours)"
}

resource "aws_cloudwatch_event_target" "backup_check" {
  rule = aws_cloudwatch_event_rule.backup_check.name
  arn  = aws_lambda_function.backup_check.arn
}

resource "aws_lambda_permission" "events" {
  statement_id  = "AllowEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.backup_check.function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.backup_check.arn
}

"""Check that RDS backups are actually happening.

Automated backups can stop silently: retention set to 0 by mistake, a
failed snapshot, transaction logs not shipping. This function runs every
6 hours and publishes two numbers to CloudWatch, which alarm when they
drift:

  BackupAgeHours     hours since the newest automated snapshot finished
  RestoreLagMinutes  how far the latest restorable time trails "now"
                     (point-in-time recovery depends on it)

If there is no snapshot at all, it publishes nothing, and the alarm treats
missing data as breaching.
"""

import logging
import os
from datetime import datetime, timezone

import boto3

log = logging.getLogger()
log.setLevel(logging.INFO)

rds = boto3.client("rds")
cloudwatch = boto3.client("cloudwatch")

DB_ID = os.environ["DB_INSTANCE_ID"]
NAMESPACE = os.environ["METRIC_NAMESPACE"]


def handler(event, context):
    now = datetime.now(timezone.utc)
    db = rds.describe_db_instances(DBInstanceIdentifier=DB_ID)["DBInstances"][0]

    metrics = []
    result = {"db": DB_ID, "retention_days": db["BackupRetentionPeriod"]}

    if db["BackupRetentionPeriod"] == 0:
        log.error("automated backups are OFF for %s", DB_ID)

    restorable = db.get("LatestRestorableTime")
    if restorable:
        lag = (now - restorable).total_seconds() / 60
        metrics.append(("RestoreLagMinutes", lag, "None"))
        result["restore_lag_minutes"] = round(lag, 1)

    snapshots = []
    paginator = rds.get_paginator("describe_db_snapshots")
    for page in paginator.paginate(DBInstanceIdentifier=DB_ID, SnapshotType="automated"):
        snapshots += [s for s in page["DBSnapshots"] if s.get("Status") == "available"]

    if snapshots:
        newest = max(s["SnapshotCreateTime"] for s in snapshots)
        age = (now - newest).total_seconds() / 3600
        metrics.append(("BackupAgeHours", age, "None"))
        result["backup_age_hours"] = round(age, 1)
        result["snapshots"] = len(snapshots)
    else:
        log.warning("no available automated snapshots for %s", DB_ID)

    if metrics:
        cloudwatch.put_metric_data(
            Namespace=NAMESPACE,
            MetricData=[
                {
                    "MetricName": name,
                    "Dimensions": [{"Name": "DBInstanceIdentifier", "Value": DB_ID}],
                    "Value": value,
                    "Unit": unit,
                }
                for name, value, unit in metrics
            ],
        )

    log.info("backup check: %s", result)
    return result

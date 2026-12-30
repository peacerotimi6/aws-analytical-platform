#!/usr/bin/env bash
# Prove the backups restore, and measure how long it takes (the real RTO).
#
# A backup you have never restored is a hope, not a backup. This script:
#   1. restores the database to its latest restorable time as a NEW,
#      temporary instance (the original is never touched),
#   2. waits for it, timing the restore,
#   3. checks it is encrypted with the same KMS key, private, and on the same
#      engine version, and (if the EKS cluster is up) that Postgres answers
#      from inside the VPC,
#   4. deletes the temporary instance, even if a check fails,
#   5. appends the result to docs/restore-tests.md.
#
# Cost: one db.t4g.micro for the 10-20 minutes it exists, a few cents.
set -euo pipefail

cd "$(dirname "$0")/.."
REGION="${REGION:-eu-west-2}"
NAME="${NAME:-ap}"
SOURCE="${1:-${NAME}-postgres}"
TARGET="${SOURCE}-restore-test-$(date +%Y%m%d%H%M%S)"
CLUSTER="${NAME}-eks"
LOG="docs/restore-tests.md"

rds() { aws rds --region "$REGION" "$@"; }

cleanup() {
  if rds describe-db-instances --db-instance-identifier "$TARGET" >/dev/null 2>&1; then
    echo "==> deleting temporary instance $TARGET"
    rds delete-db-instance --db-instance-identifier "$TARGET" \
      --skip-final-snapshot --delete-automated-backups >/dev/null
  fi
  kubectl delete pod pg-restore-check --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

src_json="$(rds describe-db-instances --db-instance-identifier "$SOURCE" --query 'DBInstances[0]')"
q() { jq -r "$1" <<<"$src_json"; }

restorable="$(q '.LatestRestorableTime')"
[[ "$restorable" != "null" ]] || { echo "No restorable time: are automated backups on?" >&2; exit 1; }

echo "==> restoring $SOURCE to $restorable as $TARGET"
start=$(date +%s)
rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier "$SOURCE" \
  --target-db-instance-identifier "$TARGET" \
  --use-latest-restorable-time \
  --db-instance-class db.t4g.micro \
  --db-subnet-group-name "$(q '.DBSubnetGroup.DBSubnetGroupName')" \
  --vpc-security-group-ids "$(q '.VpcSecurityGroups[0].VpcSecurityGroupId')" \
  --db-parameter-group-name "$(q '.DBParameterGroups[0].DBParameterGroupName')" \
  --no-publicly-accessible \
  --no-multi-az \
  --no-deletion-protection \
  --tags Key=Purpose,Value=restore-test Key=Project,Value="$NAME" >/dev/null

# The built-in waiter gives up after 30 minutes; a restore can take longer.
echo "==> waiting for $TARGET to become available"
for _ in $(seq 1 120); do
  status="$(rds describe-db-instances --db-instance-identifier "$TARGET" \
    --query 'DBInstances[0].DBInstanceStatus' --output text)"
  [[ "$status" == "available" ]] && break
  printf '    %s (%ss)\n' "$status" "$(( $(date +%s) - start ))"
  sleep 30
done
[[ "$status" == "available" ]] || { echo "Restore did not finish in 60 minutes" >&2; exit 1; }
rto_min=$(( ($(date +%s) - start + 59) / 60 ))

tgt_json="$(rds describe-db-instances --db-instance-identifier "$TARGET" --query 'DBInstances[0]')"
t() { jq -r "$1" <<<"$tgt_json"; }

fail=0
check() { # name, expected, actual
  if [[ "$2" == "$3" ]]; then echo "  ok   $1"; else echo "  FAIL $1: expected $2, got $3"; fail=1; fi
}
echo "==> checks"
check "storage encrypted"     "true"                     "$(t '.StorageEncrypted')"
check "same KMS key"          "$(q '.KmsKeyId')"         "$(t '.KmsKeyId')"
check "not public"            "false"                    "$(t '.PubliclyAccessible')"
check "same engine version"   "$(q '.EngineVersion')"    "$(t '.EngineVersion')"
check "same database name"    "$(q '.DBName')"           "$(t '.DBName')"

# Postgres answering from inside the VPC: run pg_isready in a throwaway pod.
pg="skipped (cluster not reachable)"
if aws eks describe-cluster --region "$REGION" --name "$CLUSTER" >/dev/null 2>&1; then
  aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" >/dev/null
  if kubectl run pg-restore-check --rm -i --restart=Never --image=postgres:17-alpine \
       --command -- pg_isready -h "$(t '.Endpoint.Address')" -p 5432 -t 30; then
    pg="accepting connections"
  else
    pg="NOT accepting connections"; fail=1
  fi
fi
echo "  pg_isready: $pg"

result=$([[ "$fail" == "0" ]] && echo PASS || echo FAIL)
mkdir -p docs
[[ -f "$LOG" ]] || printf '# Restore tests\n\n| Date (UTC) | Source | Restored to | Time to available | Postgres | Result |\n|---|---|---|---|---|---|\n' > "$LOG"
printf '| %s | %s | %s | %s min | %s | %s |\n' \
  "$(date -u '+%Y-%m-%d %H:%M')" "$SOURCE" "$restorable" "$rto_min" "$pg" "$result" >> "$LOG"

echo "==> $result: restored in ${rto_min} minutes (logged to $LOG)"
[[ "$fail" == "0" ]]

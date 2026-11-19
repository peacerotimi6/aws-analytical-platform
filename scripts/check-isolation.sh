#!/usr/bin/env bash
# Proves phase 3 from outside the notebook UI: for every running user server,
# it can write to its own folder, and is denied on every other user's folder.
# Needs at least two users with running servers.
set -euo pipefail

NS=jupyterhub
# "pod user" pairs. The username comes from the annotation KubeSpawner sets,
# not from the pod name, which can be escaped. (bash 3.2 safe: no mapfile.)
pairs="$(kubectl -n "$NS" get pods -l component=singleuser-server \
  -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.annotations.hub\.jupyter\.org/username}{"\n"}{end}')"
[[ "$(printf '%s\n' "$pairs" | grep -c .)" -ge 2 ]] || { echo "Start servers for at least two users first." >&2; exit 1; }

status=0
while read -r pod user; do
  while read -r _ target; do
    prefix="users/jupyter-${target}/"
    code="
import os, boto3, botocore
b = os.environ['USER_S3_BUCKET']
try:
    boto3.client('s3').put_object(Bucket=b, Key='${prefix}isolation-check.txt', Body=b'x')
    print('ALLOWED')
except botocore.exceptions.ClientError as e:
    print(e.response['Error']['Code'])
"
    # </dev/null: otherwise kubectl exec swallows the rest of the loop input.
    # The upstream scipy image has no boto3; the ECR notebook image does.
    out="$(kubectl -n "$NS" exec "$pod" -c notebook -- sh -c \
      'python -c "import boto3" 2>/dev/null || pip install -q boto3 >/dev/null 2>&1; python -c "$0"' "$code" </dev/null | tail -1)"
    if [[ "$user" == "$target" ]]; then want=ALLOWED; else want=AccessDenied; fi
    mark=ok; [[ "$out" == "$want" ]] || { mark=FAIL; status=1; }
    printf '%-4s %-28s -> %-34s %s\n' "$mark" "$pod" "$prefix" "$out"
  done <<< "$pairs"
done <<< "$pairs"
exit "$status"

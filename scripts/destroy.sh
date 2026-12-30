#!/usr/bin/env bash
# Clean teardown, in reverse order of creation, then a check for anything
# that Terraform does not own but the cluster created on its own (EBS volumes
# from PVCs, load balancers from Services, the EKS log group).
#
# Bootstrap (state bucket, OIDC roles, budget) is left in place on purpose.
# `make nuke` removes it too.
set -euo pipefail

cd "$(dirname "$0")/.."
REGION="${REGION:-eu-west-2}"
NAME="${NAME:-ap}"
CLUSTER="${NAME}-eks"

[[ -f backend.hcl ]] || { echo "backend.hcl missing; nothing to destroy (run make bootstrap first)." >&2; exit 1; }
TF_VAR_state_bucket="$(sed -n 's/^ *bucket *= *"\(.*\)"/\1/p' backend.hcl)"
export TF_VAR_state_bucket
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$HOME/.terraform.d/plugin-cache}"
mkdir -p "$TF_PLUGIN_CACHE_DIR"

stack_has_state() {
  (cd "$1" && terraform init -input=false -backend-config=../backend.hcl >/dev/null \
    && [[ -n "$(terraform state list 2>/dev/null)" ]])
}

destroy_stack() {
  local stack="$1"; shift
  if stack_has_state "$stack"; then
    echo "==> destroying $stack"
    (cd "$stack" && terraform destroy -auto-approve -input=false "$@")
  else
    echo "==> $stack: no resources in state, skipping"
  fi
}

# 1. Dashboard. Needs dummy values for its required inputs; destroy only
#    reads them from state.
destroy_stack dashboard \
  -var image_tag=destroy -var domain_name=destroy.invalid -var route53_zone_name=invalid

# 1b. Database. Its defaults skip the final snapshot and delete automated
#     backups, so nothing is left costing money.
destroy_stack database

# 2. Apps. Deleting the namespace deletes every user PVC; the EBS CSI driver
#    (still running, it lives in the platform stack) then deletes the volumes.
destroy_stack apps \
  -var 'jupyter_users=[]' -var github_oauth_client_id=destroy -var github_oauth_client_secret=destroy

# 3. Wait for those volumes to go before the CSI driver is removed with the
#    cluster. Otherwise the EBS volumes are orphaned and keep costing money.
if aws eks describe-cluster --region "$REGION" --name "$CLUSTER" >/dev/null 2>&1; then
  aws eks update-kubeconfig --region "$REGION" --name "$CLUSTER" >/dev/null
  echo "==> waiting for PersistentVolumes to be released"
  for _ in $(seq 1 30); do
    left="$(kubectl get pv --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    [[ "$left" == "0" ]] && break
    echo "    $left PV(s) left"; sleep 10
  done
fi

# 4. Platform.
destroy_stack platform -var github_repo=destroy/destroy

# 5. Leftover check.
echo "==> checking for leftovers"
fail=0

vols="$(aws ec2 describe-volumes --region "$REGION" \
  --filters "Name=tag-key,Values=kubernetes.io/cluster/${CLUSTER}" \
  --query 'Volumes[].VolumeId' --output text)"
if [[ -n "$vols" ]]; then
  echo "  !! EBS volumes left behind: $vols"
  echo "     delete with: aws ec2 delete-volume --region $REGION --volume-id <id>"
  fail=1
fi

lbs="$(aws elbv2 describe-load-balancers --region "$REGION" \
  --query "LoadBalancers[?contains(LoadBalancerName, 'k8s')].LoadBalancerArn" --output text 2>/dev/null || true)"
if [[ -n "$lbs" ]]; then
  echo "  !! Load balancers created by Kubernetes Services still exist: $lbs"
  fail=1
fi

# EKS can write one last batch of control-plane logs after Terraform deletes
# the log group, which re-creates it. A leftover group makes the next apply
# fail with "already exists", so remove it here.
lg="/aws/eks/${CLUSTER}/cluster"
if aws logs describe-log-groups --region "$REGION" --log-group-name-prefix "$lg" \
     --query 'logGroups[].logGroupName' --output text | grep -qx "$lg"; then
  echo "  -- removing re-created log group $lg"
  aws logs delete-log-group --region "$REGION" --log-group-name "$lg"
fi

if [[ "$fail" == "0" ]]; then
  echo "==> clean: no leftovers found. Bootstrap (state bucket, OIDC, budget) is still there; 'make nuke' removes it."
else
  echo "==> destroy finished WITH leftovers (see above)"; exit 1
fi

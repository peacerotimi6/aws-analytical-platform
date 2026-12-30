# AWS Analytical Platform

A small, working version of a government-style analytical platform on AWS, modelled on the
[MoJ Analytical Platform](https://user-guidance.analytical-platform.service.justice.gov.uk/).
Analysts sign in with GitHub, get their own JupyterLab server on Kubernetes, and can read and
write **only their own** folder in S3. Everything is Terraform, delivered by GitHub Actions that
sign in to AWS with OIDC. No AWS access keys exist anywhere.

The project is built in six phases. Phases 1–3 are the core. Phases 4–6 add security,
monitoring and dashboard hosting.

| Phase | Capability | Code |
|---|---|---|
| 1 | S3 remote state with native locking, VPC with private subnets, GitHub Actions → AWS through OIDC, budget alert | `bootstrap/`, `platform/network.tf` |
| 2 | EKS with a managed node group; JupyterHub (Zero to JupyterHub) with GitHub sign-in, one pod per user, idle culler | `platform/eks.tf`, `apps/jupyterhub.tf` |
| 3 | Per-user S3 folder through EKS Pod Identity, scoped to that user only | `platform/user_storage.tf`, `apps/jupyterhub.tf` |
| 4 | CloudTrail to an Object Lock bucket, GuardDuty, KMS, S3 public access block, Trivy scanning in CI | `platform/security.tf`, `platform/kms.tf`, `.github/workflows/` |
| 5 | kube-prometheus-stack (Prometheus, Alertmanager, Grafana) with platform alerts | `apps/monitoring.tf` |
| 6 | Streamlit dashboard built in CI, pushed to ECR, run on ECS Fargate behind an ALB with Cognito sign-in | `dashboard/`, `.github/workflows/images.yml` |

> **Status.** Every stack passes `terraform validate`, and both Helm charts render with the exact
> values Terraform generates (`helm template`, which checks the JupyterHub chart's strict values
> schema). The code has **not yet been applied to a real AWS account**. Record the first run in
> the [first apply log](#first-apply-log).

---

## Contents

1. [Architecture](#architecture)
2. [How per-user isolation works](#how-per-user-isolation-works)
3. [Repository layout](#repository-layout)
4. [Prerequisites](#prerequisites)
5. [Quick start](#quick-start)
6. [Step-by-step setup](#step-by-step-setup)
7. [Configuration reference](#configuration-reference)
8. [CI/CD](#cicd)
9. [Security model](#security-model)
10. [Monitoring and alerts](#monitoring-and-alerts)
11. [Day-2 operations](#day-2-operations)
12. [Tear down](#tear-down)
13. [Cost](#cost)
14. [Design decisions](#design-decisions)
15. [Problems hit and fixed](#problems-hit-and-fixed)
16. [Troubleshooting](#troubleshooting)
17. [Limitations and next steps](#limitations-and-next-steps)
18. [First apply log](#first-apply-log)
19. [Using this in a STAR answer](#using-this-in-a-star-answer)

---

## Architecture

```mermaid
flowchart LR
  subgraph GitHub
    GHA["GitHub Actions<br/>fmt · validate · tflint · Trivy<br/>plan / apply / image build"]
    OAUTH["GitHub OAuth app"]
  end

  subgraph AWS["AWS account (eu-west-2)"]
    direction LR
    STS["IAM OIDC provider<br/>plan role · apply role · ECR-push role"]
    STATE[("S3 state bucket<br/>versioned · encrypted · .tflock")]
    BUDGET["AWS Budgets<br/>50/80/100% actual + forecast"]

    subgraph VPC["VPC 10.20.0.0/16 (2 AZs)"]
      direction TB
      subgraph PUB["public subnets"]
        NAT["NAT gateway"]
        ALB["ALB + Cognito<br/>(phase 6)"]
      end
      subgraph PRIV["private subnets"]
        subgraph EKS["EKS (managed node group, AL2023)"]
          HUB["JupyterHub hub + proxy"]
          U1["jupyter-alice<br/>SA jupyter-alice"]
          U2["jupyter-bob<br/>SA jupyter-bob"]
          PIA["Pod Identity agent"]
          PROM["kube-prometheus-stack<br/>(phase 5)"]
        end
        FG["ECS Fargate<br/>Streamlit (phase 6)"]
      end
      S3EP["S3 gateway endpoint"]
    end

    ROLE["IAM role ap-jupyter-user<br/>one role, ABAC on<br/>PrincipalTag/kubernetes-service-account"]
    DATA[("S3 user data (SSE-KMS)<br/>users/jupyter-alice/<br/>users/jupyter-bob/<br/>datasets/ (read-only)")]
    ECR[("ECR<br/>notebook · dashboard")]
    SEC["CloudTrail → Object Lock bucket<br/>GuardDuty · KMS key"]
  end

  GHA -- "OIDC token → AssumeRoleWithWebIdentity" --> STS
  GHA --> STATE
  GHA -- push image --> ECR
  User((Analyst)) -- "kubectl port-forward<br/>localhost:8080" --> HUB
  HUB -- sign-in --> OAUTH
  HUB -- "spawns 1 pod per user" --> U1 & U2
  U1 & U2 -- "credentials" --> PIA --> ROLE
  U1 & U2 -- "via S3 endpoint" --> S3EP --> DATA
  Viewer((Dashboard viewer)) --> ALB --> FG
  FG --> DATA
  EKS -. pull .-> ECR
```

### What runs where

| Component | Runs on | Notes |
|---|---|---|
| Terraform state | S3 bucket `ap-tfstate-<account>-<region>` | Versioned, KMS-encrypted, TLS-only. Locking uses S3 conditional writes (`.tflock`), so there is no DynamoDB table |
| Kubernetes control plane | EKS (AWS-managed) | API, audit and authenticator logs to CloudWatch, kept 7 days |
| Worker nodes | EKS managed node group, AL2023, `t3.large` × 2 by default | Private subnets only, IMDSv2 with hop limit 1, 50 GiB encrypted gp3 root disk |
| JupyterHub hub and proxy | EKS, namespace `jupyterhub` | Hub database on a 1 GiB gp3 PVC |
| User servers | EKS, one pod per user | 0.25–1 vCPU, 1–2 GB RAM, 5 GiB home directory PVC |
| User data | S3 bucket `ap-userdata-<account>-<region>` | SSE-KMS with the platform key, bucket keys, versioned |
| Images | ECR `ap/notebook`, `ap/dashboard` | Immutable tags, scan on push, last 10 kept |
| Audit | CloudTrail (multi-region) → `ap-cloudtrail-<account>-<region>` | Object Lock, log file validation, KMS |
| Threat detection | GuardDuty | S3 data events and EKS audit logs |
| Dashboard | ECS Fargate behind an internet-facing ALB | HTTPS only, Cognito sign-in on the ALB |

---

## How per-user isolation works

The MoJ platform gives each analyst their own data access. This project does the same with
**one IAM role for all users**, using attribute-based access control (ABAC) on the session tags
that EKS Pod Identity adds.

1. The `apps` stack creates a Kubernetes service account for each allowed GitHub user, for
   example `jupyter-alice`. It also creates an **EKS Pod Identity association** from that service
   account to the shared role `ap-jupyter-user`.
2. A JupyterHub `pre_spawn_hook` makes each user's pod run as that user's own service account,
   and sets `USER_S3_BUCKET`, `USER_S3_PREFIX` and `SHARED_DATASETS` in the pod's environment.
3. When boto3 (or s3fs, or pandas) in the notebook asks for credentials, the Pod Identity agent
   assumes the role and attaches **session tags**: cluster name, namespace, pod name and
   `kubernetes-service-account = jupyter-alice`.
4. The role's policy puts that tag **inside the resource ARN**:

   ```
   arn:aws:s3:::<bucket>/users/${aws:PrincipalTag/kubernetes-service-account}/*
   ```

   So the same role resolves to a different folder for every user. A user cannot set or change
   their own session tags.
5. Every user statement also requires `kubernetes-namespace = jupyterhub`, so a service account
   with the same name in another namespace gets nothing.

| Path | Alice | Bob |
|---|---|---|
| `users/jupyter-alice/` | list, read, write, delete | denied |
| `users/jupyter-bob/` | denied | list, read, write, delete |
| `datasets/` | list, read | list, read |
| anything else in the bucket | denied | denied |

**Stopping the obvious bypass.** A notebook that could reach the node's instance metadata service
would get the node role's credentials. That path is closed twice: the node group sets the IMDS hop
limit to 1, and the JupyterHub chart adds an iptables rule in each user pod that blocks
`169.254.169.254`. Pod Identity uses a different link-local address (`169.254.170.23`), so it
still works.

**Proof.** `make check-isolation` runs inside every running user server. Each one tries to write
to every user's folder, and the script checks the result is `ALLOWED` for its own folder and
`AccessDenied` for every other one. The notebook image also includes
`/opt/examples/s3-quickstart.ipynb`, which shows the same thing from the user's side.

---

## Repository layout

```
.
├── bootstrap/                 Phase 1a. LOCAL state. Run once per account.
│   ├── state.tf               State bucket; writes ../backend.hcl
│   ├── github_oidc.tf         OIDC provider, ap-gha-plan and ap-gha-apply roles
│   ├── budget.tf              Monthly cost budget with email alerts
│   ├── variables.tf · outputs.tf · versions.tf · terraform.tfvars.example
├── platform/                  Phases 1b–4. State: platform/terraform.tfstate
│   ├── network.tf             VPC, subnets, NAT, S3 gateway endpoint
│   ├── eks.tf                 EKS cluster, add-ons, node group, access entries, EBS CSI role
│   ├── user_storage.tf        User-data bucket and the shared ap-jupyter-user role
│   ├── kms.tf                 Platform customer-managed key
│   ├── ecr.tf                 ECR repositories and the ap-gha-ecr-push role
│   ├── security.tf            CloudTrail, Object Lock bucket, GuardDuty, account S3 public access block
│   ├── variables.tf · outputs.tf · versions.tf · terraform.tfvars.example
├── apps/                      Phases 2, 3, 5. State: apps/terraform.tfstate
│   ├── jupyterhub.tf          Namespace, gp3 StorageClass, per-user SAs + associations, JupyterHub
│   ├── monitoring.tf          kube-prometheus-stack, alert rules, Alertmanager routing
│   ├── variables.tf · outputs.tf · versions.tf · terraform.tfvars.example
├── dashboard/                 Phase 6 (optional). State: dashboard/terraform.tfstate
├── database/                  Phase 7 (optional): RDS Postgres, backup-check Lambda, alarms. State: database/terraform.tfstate
│   ├── main.tf                ACM, Cognito, ALB, ECS cluster/service, IAM, DNS
│   ├── app/                   Streamlit app, requirements.txt, Dockerfile
│   └── variables.tf · versions.tf
├── images/notebook/           Notebook image: scipy-notebook + boto3/s3fs/pyarrow + quick-start notebook
├── scripts/
│   ├── destroy.sh             Ordered teardown and leftover check
│   └── check-isolation.sh     Cross-user S3 access test
├── .github/workflows/
│   ├── terraform.yml          fmt, validate, tflint, Trivy IaC, plan, apply
│   └── images.yml             Build, Trivy image scan, push to ECR
├── .tflint.hcl · .trivyignore · .gitignore
└── Makefile                   Entry point for every step
```

**Why four stacks and not one.** The Kubernetes and Helm providers need the cluster endpoint and
CA certificate when they are configured. In the same stack as the cluster, those values don't
exist on the first plan. On destroy, Terraform can also delete the cluster before the Helm
releases inside it. Keeping the cluster in `platform` and the workloads in `apps` (which reads
`platform` through `terraform_remote_state`) avoids both problems. It also means the platform
can be planned with a read-only role, and `apps` can be destroyed and rebuilt in minutes without
touching the cluster.

---

## Prerequisites

| Need | Why | Check |
|---|---|---|
| An AWS account you control | Everything runs in it | Root user has MFA; use an admin identity day to day, ideally IAM Identity Center |
| AWS CLI v2, signed in | Terraform and `aws eks get-token` use it | `aws sts get-caller-identity` |
| Terraform ≥ 1.10 (tested with 1.14) | S3 native locking needs 1.10 | `terraform version` |
| kubectl and Helm 3 | Port-forwarding, checks, debugging | `kubectl version --client`, `helm version` |
| GNU make (the macOS 3.81 is fine) | `Makefile` | `make --version` |
| A GitHub repository for this code | CI, and the OIDC trust policy names it | |
| A GitHub OAuth app | JupyterHub sign-in | See step 0 |
| About 2 GB free disk | One shared copy of the providers | The Makefile sets `TF_PLUGIN_CACHE_DIR` |
| (Phase 6 only) A domain in a Route 53 public hosted zone | The ALB needs HTTPS to use Cognito sign-in | `aws route53 list-hosted-zones` |

The default region is **eu-west-2 (London)**. To use another region, set `region` in every stack
and `REGION=` for `make`.

---

## Quick start

```bash
# 0. GitHub OAuth app: homepage http://localhost:8080
#    callback  http://localhost:8080/hub/oauth_callback

cp bootstrap/terraform.tfvars.example bootstrap/terraform.tfvars   # edit
make bootstrap

cp platform/terraform.tfvars.example platform/terraform.tfvars     # edit
make platform                                                      # ~15–20 min

cp apps/terraform.tfvars.example apps/terraform.tfvars             # edit
export TF_VAR_github_oauth_client_secret='...'
make apps

make hub              # open http://localhost:8080 and sign in
make check-isolation  # with two users' servers running

make destroy          # when finished
```

`make help` lists every target.

---

## Step-by-step setup

### Step 0: GitHub OAuth app

GitHub → Settings → Developer settings → OAuth Apps → New OAuth App:

- **Homepage URL:** `http://localhost:8080`
- **Authorization callback URL:** `http://localhost:8080/hub/oauth_callback`

Generate a client secret. Keep the client ID and secret for step 3. The callback is `localhost`
because by default JupyterHub is reached through `kubectl port-forward`, not a public endpoint
(see [design decisions](#design-decisions)).

### Step 1: Bootstrap (phase 1a)

```bash
cp bootstrap/terraform.tfvars.example bootstrap/terraform.tfvars
```

Set `github_repo` (`owner/name`) and `budget_alert_emails`. Then:

```bash
make bootstrap
```

This creates:

- the state bucket (versioned, encrypted, public access blocked, TLS-only, old versions expire
  after 90 days)
- the GitHub OIDC provider (set `create_github_oidc_provider = false` if the account already has
  one)
- `ap-gha-plan` (ReadOnlyAccess plus write access to the state bucket for lock files) and
  `ap-gha-apply` (AdministratorAccess, but only from the `production` environment)
- the monthly budget
- `backend.hcl` in the repository root (gitignored), which every other stack initialises with

Bootstrap keeps **local** state (`bootstrap/terraform.tfstate`, gitignored) because it creates the
bucket the other stacks use. Back that file up, or move it into the bucket afterwards:
add `backend "s3" { key = "bootstrap/terraform.tfstate" }` to `bootstrap/versions.tf` and run
`terraform init -backend-config=../backend.hcl -migrate-state`.

### Step 2: GitHub repository settings

Push the code to the repository named in `github_repo`, then add these under
Settings → Secrets and variables → Actions:

| Kind | Name | Value |
|---|---|---|
| variable | `TF_STATE_BUCKET` | `terraform -chdir=bootstrap output -raw state_bucket` |
| variable | `AWS_PLAN_ROLE_ARN` | `terraform -chdir=bootstrap output -raw plan_role_arn` |
| variable | `AWS_APPLY_ROLE_ARN` | `terraform -chdir=bootstrap output -raw apply_role_arn` |
| variable | `CLUSTER_ADMIN_ARNS` | JSON list, the same as `cluster_admin_arns` in `platform/terraform.tfvars`. **It must match**, or a CI apply removes your own cluster access |
| variable | `JUPYTER_USERS` | JSON list, for example `["alice","bob"]`. If empty, CI skips the apps stack |
| variable | `JUPYTER_ADMIN_USERS` | JSON list (optional) |
| variable | `GH_OAUTH_CLIENT_ID` | OAuth app client ID |
| secret | `GH_OAUTH_CLIENT_SECRET` | OAuth app client secret |
| variable | `ENABLE_MONITORING` | `true` or `false` (optional) |
| variable | `AWS_ECR_PUSH_ROLE_ARN` | after step 3: `terraform -chdir=platform output -raw ecr_push_role_arn` |

Then create an **environment** called `production` (Settings → Environments) and add yourself as
a required reviewer. Every apply then waits for your approval.

The CI jobs skip themselves until these variables exist, so pushing early is safe.

### Step 3: Platform (phases 1b–4)

```bash
cp platform/terraform.tfvars.example platform/terraform.tfvars
```

Set:

- `github_repo`
- `cluster_admin_arns`: the identity you run Terraform with. Find it with
  `aws sts get-caller-identity`. For an SSO session, the output is an *assumed-role* ARN. Use the
  role ARN without the `/aws-reserved/sso.amazonaws.com/<region>/` path:
  `arn:aws:iam::<account>:role/AWSReservedSSO_<PermissionSet>_<suffix>`.
- optionally `cluster_endpoint_public_access_cidrs` set to your IP
  (`curl -s https://checkip.amazonaws.com`). Leave it open if GitHub-hosted runners will apply the
  apps stack.

```bash
make platform
make kubeconfig
kubectl get nodes                 # 2 nodes Ready
kubectl -n kube-system get pods   # coredns, aws-node, kube-proxy, eks-pod-identity-agent, ebs-csi-*
```

### Step 4: Apps (phases 2, 3, optionally 5)

```bash
cp apps/terraform.tfvars.example apps/terraform.tfvars
```

Set `jupyter_users` (lower-case GitHub usernames), `jupyter_admin_users` and
`github_oauth_client_id`. Keep the secret out of files:

```bash
export TF_VAR_github_oauth_client_secret='...'
make apps
```

Then:

```bash
make hub     # runs kubectl port-forward; leave it running
```

Open <http://localhost:8080>, sign in with GitHub and start a server. Users not in
`jupyter_users` are refused at sign-in.

Check the phases:

```bash
kubectl -n jupyterhub get pods                          # hub, proxy, jupyter-<user>
kubectl -n jupyterhub get sa | grep jupyter-            # one SA per user
aws eks list-pod-identity-associations --cluster-name ap-eks --region eu-west-2
make check-isolation                                    # needs 2 users' servers running
```

The default image is the upstream `quay.io/jupyter/scipy-notebook`, which has no boto3. Run
`pip install boto3` in a cell, or switch to the ECR notebook image (see
[day-2 operations](#day-2-operations)).

### Step 5: Monitoring (phase 5, optional)

Set `enable_monitoring = true` in `apps/terraform.tfvars` and optionally `alert_slack_webhook_url`
(as `TF_VAR_alert_slack_webhook_url`). Then:

```bash
make apps
make grafana   # prints the admin password, opens http://localhost:3000 (user: admin)
```

Prometheus and Alertmanager:

```bash
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9090
kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-alertmanager 9093
```

(If the service names differ, `kubectl -n monitoring get svc` lists them.)

### Step 6: Dashboard (phase 6, optional)

Push to `main` so `images.yml` builds and pushes the dashboard image, and note the commit SHA.
Then:

```bash
cd dashboard
terraform init -backend-config=../backend.hcl
terraform apply \
  -var image_tag=<commit-sha> \
  -var domain_name=dash.example.com \
  -var route53_zone_name=example.com \
  -var 'dashboard_users=["you@example.com"]'
```

Cognito emails each user a temporary password. Open `https://dash.example.com`: the ALB sends you
to the Cognito sign-in page, then to the app. The app lists CSV files under `datasets/` in the user
bucket, or shows sample data when there are none.

Shared datasets are uploaded by an administrator, not by notebook users (they can only read
`datasets/`):

```bash
aws s3 cp data.csv s3://$(terraform -chdir=platform output -raw user_data_bucket)/datasets/data.csv
```

### Step 7: Database, backups and restore test (phase 7, optional)

A managed PostgreSQL 17 database on RDS, built to production habits at demo size.

```bash
make database                 # RDS + backup-check Lambda + alarms (about 10 minutes)
make backup-check             # run the Lambda now: backup age and restore lag
make restore-test             # restore the latest backup to a temporary instance, check it, delete it
```

| Concern | How it is handled |
|---|---|
| Network | Private subnets only, `publicly_accessible = false`. The security group allows 5432 from the VPC CIDR and has no egress. `rds.force_ssl = 1`, so every connection is TLS. |
| Credentials | `manage_master_user_password`: RDS generates the master password and keeps it in Secrets Manager, encrypted with the platform KMS key. It never appears in Terraform state, code or CI. IAM database authentication is on for application roles. |
| Encryption | Storage, automated snapshots, Performance Insights and the master secret all use the platform KMS key. |
| Backups | Daily automated snapshot (02:00–03:00 UTC) plus continuous transaction logs: point-in-time recovery to any second in the last 7 days. Storage autoscaling (20 to 50 GiB) so a full disk grows instead of failing. |
| Backups actually working | `backup_check` Lambda (Python, arm64, X-Ray tracing) runs every 6 hours from EventBridge. It publishes `BackupAgeHours` and `RestoreLagMinutes`; alarms fire if the newest snapshot is older than 26 hours, point-in-time recovery falls more than 15 minutes behind, the data stops arriving, or the Lambda itself errors. Least-privilege role: describe this one database and its snapshots, write to one metric namespace. |
| Backups actually restore | `scripts/restore-test.sh` restores to the latest restorable time as a new instance (the original is never touched), times it, checks encryption, KMS key, privacy and engine version, runs `pg_isready` from a pod inside the VPC, deletes the copy even on failure, and appends the result to `docs/restore-tests.md`. |
| Health | Alarms on CPU, free storage and connections, plus slow-query (>1 s), DDL and connection logging exported to CloudWatch Logs. All alarms go to one KMS-encrypted SNS topic; set `alert_email` to subscribe. |
| Production switches | `multi_az = true`, `deletion_protection = true`, `skip_final_snapshot = false`. Off by default so the demo destroys cleanly and cheaply. |

---

## Configuration reference

All variables have safe defaults unless marked **required**.

### `bootstrap/`

| Variable | Default | Description |
|---|---|---|
| `github_repo` | **required** | `owner/name` allowed to assume the CI roles |
| `budget_alert_emails` | **required** | Budget alert recipients |
| `budget_limit_usd` | `40` | Monthly budget. Alerts at 50/80/100% actual and 100% forecast |
| `github_apply_environment` | `production` | GitHub environment the apply role trusts |
| `create_github_oidc_provider` | `true` | `false` if the account already has the GitHub OIDC provider |
| `name` | `ap` | Prefix for every resource. Must be the same in every stack |
| `region` | `eu-west-2` | |

Outputs: `state_bucket`, `plan_role_arn`, `apply_role_arn`.

### `platform/`

| Variable | Default | Description |
|---|---|---|
| `github_repo` | **required** | Repository whose `main` branch may push to ECR |
| `cluster_admin_arns` | `[]` | IAM users/roles given cluster-admin. The apply role is added automatically |
| `cluster_endpoint_public_access_cidrs` | `["0.0.0.0/0"]` | Who can reach the EKS API (IAM auth still required) |
| `kubernetes_version` | `1.35` | Must be in EKS standard support |
| `node_instance_types` | `["t3.large"]` | |
| `node_capacity_type` | `ON_DEMAND` | `SPOT` is cheaper, but running notebooks die when a node is reclaimed |
| `node_min_size` / `node_desired_size` / `node_max_size` | `1` / `2` / `3` | Desired size only applies at creation |
| `vpc_cidr` | `10.20.0.0/16` | Private subnets are /20 (pods take VPC IPs), public are /24 |
| `single_nat_gateway` | `true` | `false` gives one NAT per AZ |
| `jupyterhub_namespace` | `jupyterhub` | The user role only works for pods in this namespace |
| `enable_cloudtrail` | `true` | |
| `cloudtrail_object_lock_mode` | `GOVERNANCE` | `COMPLIANCE` for production (blocks destroy until retention ends) |
| `cloudtrail_retention_days` | `1` | Object Lock retention |
| `enable_guardduty` | `true` | `false` if a detector already exists in the region |
| `manage_account_public_access_block` | `true` | Account-wide S3 public access block; removed again on destroy |

Outputs: `cluster_name`, `cluster_endpoint`, `cluster_certificate_authority_data`, `vpc_id`,
`private_subnet_ids`, `public_subnet_ids`, `user_data_bucket`, `user_data_bucket_arn`,
`jupyter_user_role_arn`, `jupyterhub_namespace`, `kms_key_arn`, `ecr_repository_urls`,
`ecr_push_role_arn`, `kubeconfig_command`, `region`.

### `apps/`

| Variable | Default | Description |
|---|---|---|
| `state_bucket` | **required** | Set automatically by the Makefile from `backend.hcl` |
| `jupyter_users` | **required** | Lower-case GitHub usernames. Each gets a service account, an association and a folder |
| `github_oauth_client_id` | **required** | |
| `github_oauth_client_secret` | **required**, sensitive | Pass as `TF_VAR_github_oauth_client_secret` |
| `jupyter_admin_users` | `[]` | JupyterHub admins (can see and stop other users' servers) |
| `jupyterhub_url` | `http://localhost:8080` | Must match the OAuth app's callback base |
| `proxy_service_type` | `ClusterIP` | `LoadBalancer` exposes plain HTTP publicly. Only use it with TLS in front |
| `singleuser_image` | `quay.io/jupyter/scipy-notebook:2026-11-16` | `{ name, tag }` |
| `cull_idle_timeout_seconds` | `1800` | Stop idle servers after 30 minutes |
| `cull_max_age_seconds` | `28800` | Stop any server after 8 hours (`0` = never) |
| `jupyterhub_chart_version` | `4.4.5` | |
| `enable_monitoring` | `false` | Phase 5 |
| `kube_prometheus_stack_chart_version` | `93.4.1` | |
| `alert_slack_webhook_url` | `""`, sensitive | Empty means alerts only show in Alertmanager |

Outputs: `jupyterhub_url`, `port_forward_command`, `user_s3_folders`, `grafana_admin_password`
(sensitive).

### `dashboard/`

| Variable | Default | Description |
|---|---|---|
| `state_bucket` | **required** | |
| `image_tag` | **required** | Dashboard image tag in ECR (the commit SHA from CI) |
| `domain_name` | **required** | e.g. `dash.example.com` |
| `route53_zone_name` | **required** | e.g. `example.com` |
| `dashboard_users` | `[]` | Emails to create Cognito users for. Self sign-up is off |
| `desired_count` | `1` | Fargate tasks |

Output: `url`.

---

## CI/CD

### `terraform.yml`

Runs on pull requests and pushes to `main` that touch Terraform.

| Job | Runs when | Role | What it does |
|---|---|---|---|
| `static` | always | none | `terraform fmt -check`, `terraform validate` on all four stacks, tflint (AWS ruleset), Trivy IaC scan failing on HIGH/CRITICAL not listed in `.trivyignore` |
| `plan` | `AWS_PLAN_ROLE_ARN` and `TF_STATE_BUCKET` set | `ap-gha-plan` (read-only) | Plans `platform`, writes the plan to the job summary |
| `apply` | push to `main`, `AWS_APPLY_ROLE_ARN` set | `ap-gha-apply`, `production` environment | Applies `platform`, then `apps` if `JUPYTER_USERS` is set |

### `images.yml`

Runs when `images/` or `dashboard/app/` change. For both the notebook and dashboard images it
builds with Docker Buildx (GitHub Actions cache), prints a Trivy report of HIGH and CRITICAL
vulnerabilities, then **fails** on any CRITICAL vulnerability that has a fix available. On `main`
it signs in as `ap-gha-ecr-push` and pushes `ap/<image>:<commit-sha>`.

### How CI signs in to AWS

```
GitHub job  ──(OIDC token: sub = repo:owner/name:environment:production)──►  STS
STS checks the role trust policy: issuer, aud = sts.amazonaws.com, sub matches
STS returns 1-hour credentials  ──►  terraform / docker push
```

| Role | Trust (`sub` claim) | Permissions |
|---|---|---|
| `ap-gha-plan` | `repo:<repo>:pull_request` or `repo:<repo>:ref:refs/heads/main` | `ReadOnlyAccess` + state bucket objects |
| `ap-gha-apply` | exactly `repo:<repo>:environment:production` | `AdministratorAccess` |
| `ap-gha-ecr-push` | exactly `repo:<repo>:ref:refs/heads/main` | Push to the two ECR repos, and KMS through ECR only |

All third-party actions are pinned to full commit SHAs, with the tag in a comment.

---

## Security model

| Control | Where | Detail |
|---|---|---|
| No long-lived AWS keys | bootstrap, CI | GitHub OIDC for CI; Pod Identity for workloads; `aws eks get-token` for Kubernetes |
| Least-privilege CI | bootstrap, `ecr.tf` | Read-only for PRs, admin only behind the reviewed `production` environment, a separate push-only role for images |
| Private compute | `network.tf`, `eks.tf` | Nodes, pods and Fargate tasks are only in private subnets |
| No public notebook endpoint | `apps` | `ClusterIP` + port-forward by default |
| Sign-in | `apps`, `dashboard` | GitHub OAuth with an explicit allow-list; Cognito with admin-created users and optional TOTP MFA |
| Per-user data isolation | `user_storage.tf` | ABAC on Pod Identity session tags, namespace condition |
| No node-role borrowing | `eks.tf`, `jupyterhub.tf` | IMDS hop limit 1 + iptables block in user pods |
| Kubernetes API tokens not mounted in user pods | `jupyterhub.tf` | `automount_service_account_token = False` |
| Encryption at rest | `kms.tf`, everywhere | Customer-managed KMS key (yearly rotation) for user data, CloudTrail and ECR; EKS secrets encrypted with the module's own key; encrypted EBS |
| Encryption in transit | bucket policies, ALB | `aws:SecureTransport` deny on every bucket; ALB uses a TLS 1.3 policy and redirects HTTP |
| S3 public access | `security.tf`, every bucket | Account-wide and per-bucket public access block; `BucketOwnerEnforced` |
| Audit | `security.tf` | Multi-region CloudTrail, log file validation, Object Lock |
| Threat detection | `security.tf` | GuardDuty: S3 data events, EKS audit logs |
| Supply chain | workflows | SHA-pinned actions, Trivy on IaC and images, immutable ECR tags, ECR scan on push |
| Cost guard-rail | `budget.tf` | Budget alerts that survive platform destroy |
| Pod security | `jupyterhub.tf` | Namespace has Pod Security `baseline` in warn/audit mode (enforce would reject the chart's NET_ADMIN init container) |

---

## Monitoring and alerts

With `enable_monitoring = true`, `apps` installs kube-prometheus-stack in namespace `monitoring`.
It includes the chart's standard Kubernetes alerts, plus these platform alerts:

| Alert | Fires when | Severity |
|---|---|---|
| `JupyterHubDown` | `/hub/metrics` unreachable for 5 minutes | critical |
| `JupyterSpawnFailures` | any failed server spawn in 15 minutes | warning |
| `JupyterUserPodPending` | a user pod Pending for 10 minutes (usually no node capacity) | warning |
| `JupyterHomeVolumeAlmostFull` | a home volume over 90% full for 15 minutes | warning |
| `NodeMemoryPressureHigh` | node memory over 85% for 10 minutes | warning |

Notes:

- Prometheus scrapes the hub at `hub.jupyterhub.svc:8081/hub/metrics`. With monitoring on, the hub
  allows unauthenticated scrapes from inside the cluster, and its network policy allows the
  `monitoring` namespace.
- The scheduler, controller manager, etcd and kube-proxy targets are turned off. EKS runs them on
  the managed control plane where they can't be scraped, and leaving them on gives permanent false
  `...Down` alerts.
- Prometheus keeps 2 days of data on `emptyDir` and Grafana has no PVC. Nothing is left to clean up
  and there's no EBS cost, but data is lost on restart. For production, add storage or use Amazon
  Managed Service for Prometheus.
- Alertmanager routes to Slack when `alert_slack_webhook_url` is set, otherwise to a `null`
  receiver. The always-firing `Watchdog` alert is routed to `null` either way.

---

## Day-2 operations

**Add or remove a user.** Edit `jupyter_users` (and `JUPYTER_USERS` in GitHub if CI applies) and
run `make apps`. This creates or removes the service account, the Pod Identity association and the
sign-in allow-list entry. Removing a user does not delete their S3 folder or home PVC.

**Use the ECR notebook image.** After `images.yml` pushes it:

```hcl
singleuser_image = {
  name = "<account>.dkr.ecr.eu-west-2.amazonaws.com/ap/notebook"
  tag  = "<commit-sha>"
}
```

Run `make apps`. New servers use it; running servers keep the old one until restarted.

**Change notebook size.** Edit `singleuser.cpu` / `singleuser.memory` / `singleuser.storage` in
`apps/jupyterhub.tf`. A bigger home volume only applies to new users. Existing PVCs can be grown
(`allow_volume_expansion = true`).

**Scale nodes.** Change `node_max_size` and apply `platform`. `desired_size` is ignored after
creation, so scale manually with
`aws eks update-nodegroup-config --scaling-config desiredSize=N ...` or add Karpenter.

**Upgrade Kubernetes.** Check `aws eks describe-cluster-versions`, raise `kubernetes_version` one
minor version, apply `platform` (control plane, then node group), and check add-ons with
`aws eks describe-addon-versions`. `upgrade_policy = STANDARD` means EKS upgrades automatically when
standard support ends, instead of charging for extended support.

**Upgrade charts.** Change `jupyterhub_chart_version` or `kube_prometheus_stack_chart_version`,
render first to check the values still pass the schema:

```bash
helm template jupyterhub jupyterhub/jupyterhub --version <new> -f <values.yaml>
```

then `make apps`.

**Check who did what.** CloudTrail event history shows every API call, including
`AssumeRoleForPodIdentity` with the session tags, so S3 access can be traced to a user.

---

## Tear down

```bash
make destroy   # dashboard → apps → wait for volumes → platform → leftover check
make nuke      # destroy, then bootstrap too (state bucket, OIDC roles, budget)
```

`scripts/destroy.sh` does this, in order:

1. Destroys `dashboard` and `apps` (whichever have resources in state). Deleting the `jupyterhub`
   namespace deletes every user PVC.
2. Waits up to 5 minutes for the PersistentVolumes to go, while the EBS CSI driver is still running
   to delete the EBS volumes behind them.
3. Destroys `platform`. All buckets use `force_destroy` (CloudTrail's works because GOVERNANCE mode
   allows bypass), ECR uses `force_delete`, and the KMS key is scheduled for deletion after 7 days.
4. Checks for leftovers: EBS volumes tagged for the cluster, load balancers created by Kubernetes,
   and the EKS log group (which EKS can re-create after deletion; the script deletes it, because
   it would make the next apply fail).

It ends with `clean: no leftovers found`, or lists what is left and exits non-zero.

After destroy, only bootstrap remains, which costs nothing. The next day, check Cost Explorer
(filter by tag `Project = ap`) to confirm spend stopped.

---

## Cost

Approximate eu-west-2 on-demand prices. Check the
[AWS Pricing Calculator](https://calculator.aws/) before relying on them.

| Item | Billed | ≈ per hour |
|---|---|---|
| EKS control plane | while the cluster exists | $0.10 |
| 2 × t3.large nodes | always (`desired_size = 2`) | $0.19 |
| NAT gateway + public IPv4 | always | $0.055 + $0.048/GB processed |
| EBS: 2 × 50 GiB node disks, 1 GiB hub, 5 GiB per user | always | $0.015 |
| KMS key | per month | ~$1/month |
| CloudTrail | first trail's management events are free; S3 storage is cents | ~0 |
| GuardDuty | 30-day free trial, then by events analysed | small |
| S3, ECR storage | per GB | cents |
| **Phases 1–5** | | **≈ $0.36/h ≈ $9/day ≈ $260/month** |
| Phase 6: ALB + 1 Fargate task (0.25 vCPU / 0.5 GB) + hosted zone | when applied | ≈ $0.04/h + $0.50/month |
| Phase 7: db.t4g.micro + 20 GiB gp3 + alerts KMS key; Lambda within free tier | when applied | ≈ $0.02/h + $1/month; a restore test adds a few cents |

- A 4-hour working session costs about **$1.50**. Build, use, then `make destroy`.
- Ways to cut cost: `node_capacity_type = "SPOT"`, `node_desired_size = 1`, keep
  `enable_monitoring = false` when you aren't demonstrating it.
- The S3 gateway endpoint keeps notebook S3 traffic off the NAT gateway, so there are no NAT data
  charges for it.
- Extended support for an old Kubernetes version would raise the control plane to $0.60/h.
  `upgrade_policy = STANDARD` prevents that.
- The budget (default $40/month) emails at 50%, 80% and 100% of actual spend and when the forecast
  passes 100%. It lives in bootstrap, so it keeps working while the platform is destroyed.

---

## Design decisions

### EKS with managed nodes for notebooks, ECS Fargate for the dashboard

| Need | EKS managed nodes | Fargate |
|---|---|---|
| EBS-backed home directory per user (PVC) | yes | no: EKS on Fargate only mounts EFS |
| DaemonSets (Pod Identity agent, node-exporter) | yes | no |
| Privileged init container that blocks the metadata IP | yes | no |
| Cached 2–3 GB notebook images | yes, on the node | no: every pod pulls again, so slow starts |
| EKS Pod Identity | yes | no: Fargate pods need IRSA |
| No nodes to patch | no | yes |

Notebooks are stateful, large and long-running, so they go on nodes. The dashboard is a small
stateless web app, so it goes on ECS Fargate: no cluster to run for it, and the ALB's built-in
Cognito sign-in means the app needs no login code.

### EKS Pod Identity instead of IRSA

| | IRSA | Pod Identity |
|---|---|---|
| Setup | IAM OIDC provider per cluster | one add-on (agent DaemonSet) |
| Trust policy | names the cluster's OIDC URL and `system:serviceaccount:ns:sa`, so it changes per cluster | trusts `pods.eks.amazonaws.com`, so the same role works on any cluster |
| Mapping | annotation on the service account | association through the EKS API (in Terraform) |
| Session tags | no | yes: cluster, namespace, service account, pod |
| Per-user scoping | a role per user, or one trust statement per user | one role, ABAC on the session tag |
| Works on Fargate / outside EKS | yes | no |

The deciding point is session tags: one role and one policy cover every user, and adding a user
is an association, not a new IAM role. As I understand it, the MoJ platform's control panel
creates an IAM role per user instead. That makes it easy to grant one user extra data sources, at
the cost of many roles. With ABAC, the equivalent is extra tags or extra statements per project.

Accepted limit: associations are one per service account (no wildcards), so users are listed in
Terraform. That list doubles as the sign-in allow-list, which is reasonable for a small platform.
A control panel (the MoJ platform's Django app) would create the association when it adds a user.

### Other decisions

- **S3 native state locking** (`use_lockfile = true`) instead of a DynamoDB table: one less
  resource, same protection.
- **Bootstrap with local state**, because it creates the bucket. It can be migrated in later.
- **Two CI roles plus an image role.** PRs can only read. The admin role trusts only the exact
  `production` environment subject with `StringEquals`, so a branch or fork can't assume it. Admin
  on the apply role is a deliberate sandbox trade-off. In a shared account I would use a scoped
  policy and a permissions boundary on every role it creates.
- **Explicit EKS access entries** instead of "cluster creator is admin". The creator entry is
  computed from whoever runs the plan, so a laptop apply followed by a CI apply would swap one for
  the other.
- **No public JupyterHub endpoint by default.** `ClusterIP` plus `kubectl port-forward` means
  nothing is on the internet, there is no load balancer to pay for or leave behind, and the OAuth
  callback is a stable `localhost` URL. Production would use the AWS Load Balancer Controller, an
  ALB with an ACM certificate, and a real domain.
- **Single NAT gateway, 2 AZs.** About half the cost of one NAT per AZ. One AZ outage would cut
  egress, which is acceptable for a sandbox.
- **CloudTrail Object Lock in GOVERNANCE mode for 1 day.** Normal users can't change or delete
  logs, but an admin can still destroy the stack. COMPLIANCE would block even root, which is right
  for production and wrong for something that must destroy cleanly.
- **GuardDuty without Runtime Monitoring.** Automated runtime monitoring creates a GuardDuty-owned
  VPC endpoint and security group inside the VPC, which Terraform doesn't own and which blocks VPC
  deletion.
- **`upgrade_policy = STANDARD`**, to avoid paying 6× for extended support.
- **Trivy gate on fixable CRITICALs only**, with HIGH reported but not blocking. A hard gate on
  every HIGH in a large data-science image would block every build and teach people to ignore it.
- **Image pre-puller and user scheduler turned off** (`prePuller`, `userScheduler`) for faster,
  predictable applies on a small cluster. The cost is a slow first spawn on each new node.

---

## Problems hit and fixed

These came up while building and checking the code, before any `apply`.

1. **The node disk size was silently ignored.** The EKS module's `disk_size` only works when the
   module does *not* build a launch template, and by default it does. The 20 GiB default fills up
   after a few 3 GB notebook images. Found by reading the module source; fixed with
   `block_device_mappings`.
2. **Cluster admin would flip between laptop and CI.** `enable_cluster_creator_admin_permissions`
   uses the identity running the plan, so a CI apply would replace the laptop user's access entry.
   Fixed with explicit access entries for the apply role plus `cluster_admin_arns`.
3. **Terraform ate the IAM policy variable.** `${aws:PrincipalTag/...}` is also Terraform
   interpolation syntax. Escaped as `$${...}`.
4. **The disk filled up during `terraform init`.** Each stack downloaded its own copy of the AWS
   provider (700–850 MB each). Fixed with a shared `TF_PLUGIN_CACHE_DIR`, which the Makefile and CI
   now set.
5. **The Makefile didn't work on macOS.** macOS ships make 3.81, which ignores `.ONESHELL`, so
   `cd stack` didn't carry over to the next line. Recipes now use `cd x && ...`. The isolation
   script also avoids `mapfile` (bash 3.2) and needed `</dev/null` on `kubectl exec`, which
   otherwise read the rest of the loop's input.
6. **Helm values tested before any cluster existed.** The JupyterHub chart has a strict values
   schema, so a typo would fail at apply time, 15 minutes into a run. Both charts were rendered
   with `helm template` using the values Terraform generates.
7. **The first CI run failed the Trivy IaC scan (2026-11-20).** Two HIGH findings: `DS-0002`
   (notebook Dockerfile had no `USER` line; the base image runs as `jovyan`, but nothing said so)
   and `AWS-0132` (state bucket encrypted with the AWS-managed key, not a customer-managed key).
   Fixed the first by adding `USER ${NB_UID}`. Accepted the second as a written-down risk in
   `.trivyignore`: bootstrap is the free foundation, and a CMK adds cost and a key policy for
   little gain in a one-person sandbox. The gate worked as intended: a finding is either fixed
   or explicitly accepted with a reason, never silently ignored.
8. **CI could not sign in to AWS: `Not authorized to perform sts:AssumeRoleWithWebIdentity`
   (2026-11-20).** The OIDC provider and role existed, so the trust condition was the suspect.
   `gh api repos/<owner>/<repo>/actions/oidc/customization/sub` showed the repository uses
   GitHub's **immutable subject**: the token's `sub` was
   `repo:peacerotimi6@167862157/aws-analytical-platform@1464863340:ref:refs/heads/main`, while the
   role trusted `repo:peacerotimi6/aws-analytical-platform:ref:refs/heads/main`. Rather than switch
   GitHub back to the name-only format, the trust policies now take the subject prefix as a
   variable (`github_oidc_subject_prefix`, and the `OIDC_SUBJECT_PREFIX` repo variable in CI). The
   ID-based subject is the safer one: if the repo were deleted and someone re-created one with the
   same name, its tokens would not match. `terraform plan` on bootstrap showed exactly 2 in-place
   changes (the two trust policies) before applying.

Known pitfalls designed around (not hit, because the code avoids them):

- PVC-backed EBS volumes left behind after the cluster is deleted → namespace deleted while the
  EBS CSI driver still runs, then `destroy.sh` waits for the volumes.
- EKS re-creating its CloudWatch log group after Terraform deletes it → removed by `destroy.sh`.
- `LoadBalancer` Services leaving ELBs and security groups that block VPC deletion → `ClusterIP`
  by default, and `destroy.sh` checks.
- No default StorageClass on EKS ≥ 1.30, so the hub PVC stays Pending → `apps` creates an
  encrypted gp3 default class.
- Permanent false alerts for control-plane components on EKS → those targets are turned off.
- Pods borrowing the node IAM role through IMDS → hop limit 1 and the iptables block.
- Pod Identity credentials missing because a pod started before its association existed → the
  Helm release depends on the associations.

---

## Troubleshooting

| Symptom | First thing to check |
|---|---|
| `make bootstrap`: `EntityAlreadyExists` for the OIDC provider | set `create_github_oidc_provider = false` |
| `make platform`: GuardDuty detector already exists | set `enable_guardduty = false` |
| `make platform`: `kubernetes_version` rejected | pick one from `aws eks describe-cluster-versions --region eu-west-2` |
| `make platform`: `NoSuchEntity` for `ap-gha-apply` or the OIDC provider | run `make bootstrap` first, with the same `name` |
| `make apps` / kubectl: `Unauthorized`, or asks for credentials | your ARN isn't in `cluster_admin_arns` (for SSO use the role ARN without `/aws-reserved/...`) |
| CI apply removed your cluster access | `CLUSTER_ADMIN_ARNS` in GitHub doesn't match your tfvars |
| CI `apply apps` times out reaching the cluster | `cluster_endpoint_public_access_cidrs` excludes GitHub runners |
| hub pod Pending | `kubectl -n jupyterhub get pvc`: no default StorageClass, or the EBS CSI add-on isn't healthy |
| GitHub sign-in: `redirect_uri mismatch` | OAuth app callback must be exactly `<jupyterhub_url>/hub/oauth_callback` |
| sign-in works but `403 Forbidden` | the user isn't in `jupyter_users`, or the name has upper case |
| user server never becomes ready | `kubectl -n jupyterhub describe pod jupyter-<user>`: usually image pull time (raise `startTimeout`) or no node capacity |
| `Unable to locate credentials` in a notebook | `kubectl -n jupyterhub get pod jupyter-<user> -o yaml \| grep AWS_CONTAINER`. If missing, the association was created after the pod; restart the server |
| `AccessDenied` on the user's own folder | find `AssumeRoleForPodIdentity` in CloudTrail and check the session tags; then the `aws:SourceArn` trust condition and the namespace condition |
| `ModuleNotFoundError: boto3` | default upstream image; `pip install boto3` or use the ECR notebook image |
| CI Trivy IaC scan fails | read the finding: fix it, or add the ID to `.trivyignore` with a reason |
| `make destroy` lists leftovers | delete what it prints, then run it again |
| next apply fails: log group already exists | `aws logs delete-log-group --log-group-name /aws/eks/ap-eks/cluster` |

---

## Limitations and next steps

- **JupyterLab only.** The MoJ platform also offers RStudio and VS Code. Next: a `profileList` with
  `rocker` and `code-server` images, using the same per-user identity.
- **No public ingress.** Next: AWS Load Balancer Controller, an ALB Ingress, ACM, and a domain.
- **Users live in Terraform.** Next: a small control panel (Django, like the MoJ platform) that
  creates users, service accounts and associations through the API.
- **Static node group.** Next: Karpenter, to add right-sized nodes when users spawn and remove
  them when the culler stops servers.
- **Admin apply role.** Next: a scoped policy and a permissions boundary.
- **Network policies are defined but not enforced.** The VPC CNI doesn't enforce them by default.
  Next: turn on VPC CNI network policy support and test the egress rules.
- **Monitoring is ephemeral.** Next: persistent storage, or Amazon Managed Service for
  Prometheus and Amazon Managed Grafana.
- **Not yet applied.** The first apply will confirm the Trivy and tflint findings and the Pod
  Identity trust condition.

---

## First apply log

Fill this in on the first real run. It's the evidence for the interview.

| Date | Step | Time taken | What happened / what I changed |
|---|---|---|---|
| | `make bootstrap` | | |
| | First CI run (static, plan) | | |
| | `make platform` | | |
| | `make apps` | | |
| | Signed in, started a server | | |
| | `make check-isolation` result | | |
| | Idle culler stopped a server | | |
| | `make database` | | |
| | `make backup-check` output | | |
| | `make restore-test`: time to restore, result | | |
| | `make destroy`: clean? | | |
| | Cost Explorer next day | | |

---

## Using this in a STAR answer

- **Situation:** the role runs an analytical platform like the MoJ one (JupyterLab and RStudio on
  AWS for analysts), and most of my project work had been on Azure.
- **Task:** build a small version on AWS that shows the parts that matter: secure CI/CD,
  multi-tenant notebooks and per-user data isolation, able to come up and be destroyed cheaply.
- **Action:** Terraform in four stacks with S3-locked remote state; GitHub OIDC with separate plan,
  apply and image-push roles; EKS with JupyterHub; per-user S3 access with one IAM role using Pod
  Identity session tags (ABAC), with two layers stopping notebooks reaching the node role;
  CloudTrail with Object Lock, GuardDuty and KMS; Trivy in CI; Prometheus alerts; a destroy script
  that checks for leftovers.
- **Result:** from the first apply log: time to build, the isolation check output, the cost of a
  session, and that destroy came back clean.
- **What I'd do next:** see [limitations and next steps](#limitations-and-next-steps).

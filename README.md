# AWS Analytical Platform (small version)

A small working version of an analytical platform like the MoJ Analytical
Platform: analysts sign in with GitHub, get their own JupyterLab server on
Kubernetes, and can read and write **only their own** S3 folder. Built on AWS
with Terraform and GitHub Actions, in phases.

| Phase | What | Where | Status |
|---|---|---|---|
| 1 | S3 remote state with native locking, VPC with private subnets, GitHub Actions → AWS through OIDC (no access keys), AWS Budgets alert | `bootstrap/`, `platform/network.tf` | written, validated |
| 2 | EKS with a managed node group, JupyterHub (Zero to JupyterHub chart), GitHub sign-in, one pod per user, idle culler | `platform/eks.tf`, `apps/jupyterhub.tf` | written, validated, chart rendered |
| 3 | Per-user S3 folder through **EKS Pod Identity**, scoped by session tag | `platform/user_storage.tf`, `apps/jupyterhub.tf` | written, validated |
| 4 | CloudTrail to an Object Lock bucket, GuardDuty, KMS, S3 public access block, Trivy in CI | `platform/security.tf`, `platform/kms.tf`, `.github/workflows/` | written, validated |
| 5 | kube-prometheus-stack with platform alerts | `apps/monitoring.tf` (`enable_monitoring = true`) | written, validated, chart rendered |
| 6 | Streamlit dashboard: built in CI, pushed to ECR, ECS Fargate behind an ALB with Cognito sign-in | `dashboard/`, `.github/workflows/images.yml` | written, validated |

"Validated" means `terraform validate` passes for every stack and the Helm
charts render with the exact values Terraform generates (`helm template`,
which checks the JupyterHub chart's strict values schema). **Nothing has been
applied to a real AWS account yet**: see [First apply log](#first-apply-log).

---

## Architecture

```mermaid
flowchart LR
  subgraph GitHub
    GHA["GitHub Actions<br/>fmt · validate · tflint · Trivy<br/>plan / apply"]
    OAUTH["GitHub OAuth app"]
  end

  subgraph AWS["AWS account (eu-west-2)"]
    direction LR
    STS["IAM OIDC provider<br/>plan role · apply role · ECR-push role"]
    STATE[("S3 state bucket<br/>versioned · encrypted · .tflock")]
    BUDGET["AWS Budgets<br/>50/80/100% + forecast"]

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

### How per-user isolation works (phase 3)

1. `apps` creates a Kubernetes service account per allowed GitHub user
   (`jupyter-alice`) and an **EKS Pod Identity association** from that service
   account to **one** shared IAM role, `ap-jupyter-user`.
2. A hub `pre_spawn_hook` sets each user's pod to run as their own service
   account.
3. When boto3 in the notebook asks for credentials, Pod Identity assumes the
   role and attaches **session tags**, including
   `kubernetes-service-account = jupyter-alice`.
4. The role's policy uses that tag *inside the resource ARN*:
   `arn:aws:s3:::<bucket>/users/${aws:PrincipalTag/kubernetes-service-account}/*`.
   The same role resolves to a different folder for every user, and a user
   cannot change their own session tags.
5. Second-layer controls: the policy also requires
   `kubernetes-namespace = jupyterhub`; node IMDS hop limit is 1 and the chart
   blocks `169.254.169.254` with iptables, so a notebook cannot fall back to the
   node role's credentials.

`make check-isolation` proves it: every running user server tries to write to
every user's folder and must get `ALLOWED` for its own and `AccessDenied` for
everyone else's.

---

## Repository layout

```
bootstrap/   local state. State bucket, GitHub OIDC provider, plan/apply roles, budget. Writes ../backend.hcl
platform/    VPC, EKS + node group + add-ons, user-data bucket + shared user role, KMS, ECR, CloudTrail, GuardDuty
apps/        namespace, StorageClass, per-user service accounts + Pod Identity associations, JupyterHub, monitoring
dashboard/   (phase 6) ACM, Cognito, ALB, ECS Fargate service; app/ has the Streamlit code and Dockerfile
images/      notebook image (upstream scipy-notebook + boto3/s3fs + a quick-start notebook)
scripts/     destroy.sh (ordered teardown + leftover check), check-isolation.sh
.github/     terraform.yml (lint, scan, plan, apply), images.yml (build, Trivy, push)
```

Why four stacks instead of one: the Kubernetes and Helm providers need the
cluster endpoint at configure time, which does not exist on the first plan
if the cluster is in the same stack, and on destroy Terraform may remove the
cluster before the Helm releases inside it. Splitting `platform` and `apps`
fixes both, and lets the platform be planned with a read-only role.

---

## Running it

You do every step that touches AWS credentials yourself. Nothing in this repo
stores credentials.

### 0. Before you start

- An AWS account you control, root user with MFA, and an admin identity for
  daily use (IAM Identity Center is best). Sign in with `aws configure sso` /
  `aws sso login`. Check with `aws sts get-caller-identity`.
- Terraform ≥ 1.10, AWS CLI v2, kubectl, Helm.
- A GitHub repository for this code.
- A **GitHub OAuth app** (GitHub → Settings → Developer settings → OAuth Apps):
  homepage `http://localhost:8080`, callback
  `http://localhost:8080/hub/oauth_callback`. Keep the client ID and secret.

### 1. Bootstrap (phase 1a)

```bash
cp bootstrap/terraform.tfvars.example bootstrap/terraform.tfvars   # edit it
make bootstrap
```

Creates the state bucket, the OIDC provider, the `ap-gha-plan` and
`ap-gha-apply` roles and the budget, and writes `backend.hcl` (gitignored).

Then in the GitHub repository:

| Kind | Name | Value |
|---|---|---|
| variable | `TF_STATE_BUCKET` | `terraform -chdir=bootstrap output -raw state_bucket` |
| variable | `AWS_PLAN_ROLE_ARN` | `... output -raw plan_role_arn` |
| variable | `AWS_APPLY_ROLE_ARN` | `... output -raw apply_role_arn` |
| variable | `CLUSTER_ADMIN_ARNS` | JSON list, same as `cluster_admin_arns` in `platform/terraform.tfvars`. **Must match**, or a CI apply removes your own cluster access |
| variable | `JUPYTER_USERS` | JSON list, e.g. `["alice","bob"]` |
| variable | `GH_OAUTH_CLIENT_ID` | OAuth app client ID |
| secret | `GH_OAUTH_CLIENT_SECRET` | OAuth app client secret |
| variable | `AWS_ECR_PUSH_ROLE_ARN` | after step 2: `terraform -chdir=platform output -raw ecr_push_role_arn` |
| environment | `production` | add yourself as a required reviewer |

### 2. Platform (phases 1b–4), about 15–20 minutes

```bash
cp platform/terraform.tfvars.example platform/terraform.tfvars   # edit it
make platform
make kubeconfig && kubectl get nodes
```

### 3. Apps (phases 2, 3, 5)

```bash
cp apps/terraform.tfvars.example apps/terraform.tfvars   # edit it
export TF_VAR_github_oauth_client_secret='...'           # not in a file
make apps
make hub            # leave running, open http://localhost:8080
```

Sign in with GitHub, start a server, then in another terminal:

```bash
make check-isolation      # needs two users with running servers
```

To test the idle culler quickly, set `cull_idle_timeout_seconds = 120`,
apply, leave a server idle, and watch `kubectl -n jupyterhub get pods -w`.

Monitoring: set `enable_monitoring = true`, `make apps`, then `make grafana`.

Notebook image: once `images.yml` has pushed to ECR, set `singleuser_image`
to the ECR URL and the commit SHA. It includes `/opt/examples/s3-quickstart.ipynb`.
The default upstream image has no boto3; run `pip install boto3` in a cell.

### 4. Dashboard (phase 6, optional)

Needs a domain in a Route 53 public hosted zone (ALB sign-in needs HTTPS).

```bash
cd dashboard && terraform init -backend-config=../backend.hcl
terraform apply -var image_tag=<sha> -var domain_name=dash.example.com \
  -var route53_zone_name=example.com -var 'dashboard_users=["you@example.com"]'
```

### 5. Tear down

```bash
make destroy    # dashboard → apps → wait for EBS volumes → platform → leftover check
make nuke       # also removes bootstrap (state bucket, OIDC roles, budget)
```

`destroy` ends with `clean: no leftovers found` or lists what is left.

---

## Design decisions

### EKS with managed nodes for notebooks, Fargate for the dashboard

| Need | EKS managed nodes | Fargate |
|---|---|---|
| Home directory on an EBS volume per user (PVC) | yes | no: EKS on Fargate only mounts EFS |
| DaemonSets (Pod Identity agent, node-exporter) | yes | no |
| Privileged init container that blocks the metadata IP | yes | no |
| Cached 2–3 GB notebook images on the node | yes | no: every pod pulls again, so slow starts |
| EKS Pod Identity | yes | **no**, Fargate pods need IRSA |
| No nodes to patch | no | yes |

Notebooks are stateful, large and long-running, so they go on nodes. The
dashboard is a small stateless web app, so it goes on **ECS** Fargate: no
cluster to run for it, and the ALB's built-in Cognito sign-in means the app
needs no login code.

### EKS Pod Identity instead of IRSA

| | IRSA | Pod Identity |
|---|---|---|
| Setup | IAM OIDC provider per cluster | one add-on (agent DaemonSet) |
| Trust policy | names the cluster's OIDC URL and the `system:serviceaccount:ns:sa` subject, so it changes per cluster | trusts `pods.eks.amazonaws.com`, so the same role works on any cluster |
| Mapping | annotation on the service account | association through the EKS API (managed in Terraform) |
| Session tags | no | yes: cluster, namespace, service account, pod |
| Per-user scoping | a role per user, or one trust statement per user | **one role**, ABAC on the session tag |
| Works on Fargate / outside EKS | yes | no |

The deciding point is session tags: one role and one policy cover every
user, and adding a user is a Pod Identity association rather than a new IAM
role. As I understand it, the MoJ platform's control panel creates an IAM
role per user instead. That makes it easy to grant one user extra data
sources, at the cost of many roles. With ABAC the equivalent is extra tags or
extra statements per project.

Limits I accepted: associations are one per service account (no wildcards),
so users are listed in Terraform. That is also the access list, which is
reasonable for a small platform. A control panel (the MoJ platform's Django
app) would create the association when it adds a user.

### Other decisions

- **S3 native state locking** (`use_lockfile = true`, Terraform ≥ 1.10)
  instead of a DynamoDB table: one less resource, same safety.
- **Bootstrap with local state.** It creates the state bucket, so it cannot
  use it on its first run. It is small and changes rarely. It can be migrated
  into the bucket later with `terraform init -migrate-state`.
- **Two CI roles.** Pull requests get a read-only role. The admin apply role
  trusts only the `production` environment subject
  (`repo:<owner>/<repo>:environment:production`, `StringEquals`), so a
  branch or fork cannot assume it. A third role can only push to the two ECR
  repositories. Admin on the apply role is a deliberate sandbox trade-off. In
  a shared account I would use a scoped policy plus a permissions boundary on
  every role it creates.
- **Explicit EKS access entries** instead of "cluster creator is admin". The
  creator entry is computed from whoever runs the plan, so a laptop apply
  followed by a CI apply would replace one with the other.
- **No public JupyterHub endpoint by default.** `ClusterIP` plus
  `kubectl port-forward` means nothing is on the internet, there is no load
  balancer to pay for or leave behind, and the OAuth callback is a stable
  `localhost` URL. Production would use the AWS Load Balancer Controller,
  an ALB with an ACM certificate, and a real domain.
- **Single NAT gateway, 2 AZs.** About half the cost of one NAT per AZ. The
  risk is that one AZ outage cuts egress, which is acceptable for a sandbox.
- **S3 gateway endpoint.** Notebook S3 traffic does not go through NAT,
  which avoids NAT data charges and keeps it on the AWS network.
- **CloudTrail Object Lock in GOVERNANCE mode, 1 day.** Logs cannot be
  changed or deleted by normal users, but an admin can still destroy the
  stack. COMPLIANCE mode would block even root, which is right for
  production and wrong for something that must `destroy` cleanly.
- **GuardDuty with EKS audit logs and S3 data events, Runtime Monitoring
  off.** Automated runtime monitoring creates a GuardDuty-owned VPC endpoint
  and security group in the VPC, which Terraform does not own and which
  blocks VPC deletion.
- **`upgrade_policy = STANDARD`.** When a Kubernetes version leaves standard
  support, EKS upgrades it instead of moving it to extended support, which
  costs six times more per hour for the control plane.
- **Actions pinned to commit SHAs**, Trivy gate on fixable CRITICAL CVEs, and
  a HIGH/CRITICAL report that doesn't block. A hard gate on every unfixed HIGH
  in a data-science image would block every build and teach people to ignore it.

---

## Cost notes

Approximate eu-west-2 on-demand prices. Check the AWS Pricing Calculator
before relying on them.

| Item | Running | Per hour |
|---|---|---|
| EKS control plane | always while the cluster exists | ~$0.10 |
| 2 × t3.large nodes | always (`desired_size = 2`) | ~$0.19 |
| NAT gateway + its public IPv4 | always | ~$0.055 + data |
| EBS: 2 × 50 GiB node disks, hub 1 GiB, 5 GiB per user | always | ~$0.015 |
| KMS key, CloudTrail (first trail), GuardDuty (30-day trial), S3 | always | cents per day |
| **Phases 1–5 total** | | **≈ $0.36/h ≈ $9/day** |
| Phase 6: ALB + 1 Fargate task (0.25 vCPU / 0.5 GB) + hosted zone | when applied | ≈ $0.04 |

A 4-hour working session costs about $1.50. Leaving it up for a month costs
about $260, which is why the budget alert exists and `make destroy` is
tested. Cheaper options: `node_capacity_type = "SPOT"` (notebooks can be
killed), `node_desired_size = 1`. The bootstrap stack costs nothing to keep.
The KMS key costs about $1/month and is billed until its 7-day deletion
window ends.

---

## Problems hit and fixed

These came up while building and checking the code, before any `apply`.

1. **The node disk size was silently ignored.** The EKS module's `disk_size`
   only works when the module does *not* build a launch template, and by
   default it does. The 20 GiB default disk fills up after a few 3 GB notebook
   images. Found by reading the module source; fixed with
   `block_device_mappings`.
2. **Cluster admin would flip between laptop and CI.**
   `enable_cluster_creator_admin_permissions` uses the identity running the
   plan, so a CI apply would replace the laptop user's access entry. Fixed
   with explicit access entries for the apply role plus `cluster_admin_arns`.
3. **Terraform ate the IAM policy variable.** `${aws:PrincipalTag/...}` is
   Terraform interpolation syntax too. Escaped as `$${...}`.
4. **The disk filled up during `terraform init`.** Every stack downloaded its
   own copy of the AWS provider (700–850 MB each). Fixed with a shared
   `TF_PLUGIN_CACHE_DIR`, which the Makefile and CI now set.
5. **The Makefile didn't work on macOS.** The make that ships with macOS is
   3.81, which ignores `.ONESHELL`, so `cd stack` didn't carry to the next
   line. Rewrote recipes as `cd x && ...`. The isolation script also avoided
   `mapfile` (bash 3.2) and needed `</dev/null` on `kubectl exec`, which
   otherwise read the rest of the loop's input.
6. **Helm values tested before any cluster existed.** The JupyterHub chart
   has a strict values schema, so a typo fails at apply time, 15 minutes into
   a run. Rendered both charts with `helm template` using the values
   Terraform generates.

Known pitfalls designed around (not hit, because the code avoids them):

- PVC-backed EBS volumes left behind after the cluster is deleted →
  `destroy.sh` deletes the namespace while the EBS CSI driver still runs, and
  waits for the volumes to go.
- EKS re-creating its CloudWatch log group after Terraform deletes it → removed
  by `destroy.sh`, otherwise the next apply fails with "already exists".
- `LoadBalancer` Services leaving ELBs and security groups that block VPC
  deletion → ClusterIP by default, and `destroy.sh` checks for leftovers.
- No default StorageClass on EKS ≥ 1.30 → the hub PVC stays Pending; `apps`
  creates a default encrypted gp3 class.
- Permanent `KubeSchedulerDown`/`KubeControllerManagerDown` alerts on EKS →
  those scrape targets are turned off.
- Pods borrowing the node IAM role through IMDS → hop limit 1 and iptables
  block.

## If something fails on first apply

| Symptom | First thing to check |
|---|---|
| `make platform`: `GuardDuty detector already exists` | the account has one: set `enable_guardduty = false` |
| `make platform`: `EntityAlreadyExists` for the OIDC provider (bootstrap) | set `create_github_oidc_provider = false` |
| `make apps`: `Unauthorized` / `the server has asked for the client to provide credentials` | your ARN is not in `cluster_admin_arns` (for SSO use the role ARN without `/aws-reserved/...`) |
| `kubernetes_version` rejected | pick one from `aws eks describe-cluster-versions --region eu-west-2` |
| hub pod Pending | `kubectl -n jupyterhub get pvc`: no default StorageClass, or the EBS CSI add-on is not healthy |
| user server never becomes ready | `kubectl -n jupyterhub describe pod jupyter-<user>`: usually image pull time (raise `startTimeout`) or no node capacity |
| notebook S3 call: `Unable to locate credentials` | `kubectl -n jupyterhub get pod jupyter-<user> -o yaml \| grep AWS_CONTAINER`: if missing, the association was created after the pod; restart the server |
| notebook S3 call: `AccessDenied` on own folder | check the session tags in CloudTrail (`AssumeRoleForPodIdentity`); then the `aws:SourceArn` trust condition and the namespace condition |
| `make destroy` lists leftovers | delete what it prints, then run it again |

## First apply log

Fill this in on the first real run. It's your evidence for the interview.

| Date | Step | Time taken | What happened / what I changed |
|---|---|---|---|
| | `make bootstrap` | | |
| | `make platform` | | |
| | `make apps` | | |
| | `check-isolation` result | | |
| | `make destroy`: clean? | | |
| | Cost Explorer next day | | |

---

## Using this in a STAR answer

- **Situation:** the role is about running an analytical platform like the MoJ
  one (JupyterLab and RStudio on AWS for analysts), and most of my project
  work had been on Azure.
- **Task:** build a small version on AWS that shows the parts that matter:
  secure CI/CD, multi-tenant notebooks, and per-user data isolation, all able
  to come up and be destroyed cheaply.
- **Action:** Terraform in four stacks with S3-locked remote state; GitHub
  OIDC with separate plan, apply and image-push roles; EKS with JupyterHub;
  per-user S3 access with one IAM role using Pod Identity session tags (ABAC),
  with two layers stopping notebooks reaching the node role; CloudTrail with
  Object Lock, GuardDuty, KMS; Trivy in CI; Prometheus alerts; a destroy
  script that checks for leftovers.
- **Result:** fill in from the first apply log: time to build, the isolation
  check output, the cost of a session, and that `destroy` came back clean.
- **Lessons / what I'd do next:** an AWS Load Balancer Controller ingress
  with TLS, Karpenter for scaling notebook nodes, a control panel that
  creates users and associations, and RStudio and VS Code profiles.

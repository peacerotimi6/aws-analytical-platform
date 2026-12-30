# Order matters: bootstrap -> platform -> apps -> (dashboard, database).
# Destroy runs the other way round; see scripts/destroy.sh.

# Written for the GNU make 3.81 that ships with macOS: no .ONESHELL, so each
# recipe line that needs a directory does its own `cd x &&`.
SHELL := /bin/bash

REGION ?= eu-west-2
NAME   ?= ap

# One shared provider download for all four stacks. Without it every stack
# keeps its own ~700 MB copy of the AWS provider.
export TF_PLUGIN_CACHE_DIR ?= $(HOME)/.terraform.d/plugin-cache
$(shell mkdir -p $(TF_PLUGIN_CACHE_DIR))

STATE_BUCKET = $(shell sed -n 's/^ *bucket *= *"\(.*\)"/\1/p' backend.hcl 2>/dev/null)
export TF_VAR_state_bucket = $(STATE_BUCKET)

.PHONY: help bootstrap platform apps dashboard database restore-test backup-check kubeconfig hub grafana check-isolation destroy nuke fmt validate

help:
	@grep -E '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) | awk -F':.*?## ' '{printf "  %-16s %s\n", $$1, $$2}'

bootstrap: ## Phase 1a: state bucket, GitHub OIDC roles, budget (local state)
	cd bootstrap && terraform init -input=false && terraform apply

platform: backend.hcl ## Phase 1b-4: VPC, EKS, user bucket, KMS, CloudTrail, GuardDuty, ECR
	cd platform && terraform init -input=false -backend-config=../backend.hcl && terraform apply

apps: backend.hcl ## Phase 2,3,5: JupyterHub, per-user identity, monitoring
	cd apps && terraform init -input=false -backend-config=../backend.hcl && terraform apply

dashboard: backend.hcl ## Phase 6 (optional): Streamlit on ECS Fargate behind ALB + Cognito
	cd dashboard && terraform init -input=false -backend-config=../backend.hcl && terraform apply

database: backend.hcl ## Phase 7 (optional): RDS Postgres, backups, backup-check Lambda, alarms
	cd database && terraform init -input=false -backend-config=../backend.hcl && terraform apply

backup-check: ## Run the backup-check Lambda now and show what it found
	aws lambda invoke --region $(REGION) --function-name $(NAME)-postgres-backup-check /dev/stdout

restore-test: ## Restore the latest backup to a temporary instance, check it, time it, delete it
	./scripts/restore-test.sh

kubeconfig: ## Point kubectl at the cluster
	aws eks update-kubeconfig --region $(REGION) --name $(NAME)-eks

hub: kubeconfig ## Open JupyterHub on http://localhost:8080 (no public endpoint)
	kubectl -n jupyterhub port-forward svc/proxy-public 8080:80

grafana: kubeconfig ## Open Grafana on http://localhost:3000 (user admin)
	@echo "password: $$(cd apps && terraform output -raw grafana_admin_password)"
	kubectl -n monitoring port-forward svc/kps-grafana 3000:80

check-isolation: kubeconfig ## Prove user A cannot read user B's folder (needs 2 running servers)
	./scripts/check-isolation.sh

destroy: ## Tear down dashboard, apps and platform in the right order and check for leftovers
	./scripts/destroy.sh

nuke: destroy ## destroy, then also remove bootstrap (state bucket, OIDC roles, budget)
	cd bootstrap && terraform destroy

backend.hcl:
	@echo "backend.hcl is missing: run 'make bootstrap' first." >&2; exit 1

fmt: ## Format all Terraform
	terraform fmt -recursive

validate: ## terraform validate every stack without touching state
	set -e; for d in bootstrap platform apps dashboard; do \
	  echo "== $$d"; \
	  (cd $$d && terraform init -backend=false -input=false >/dev/null && terraform validate); \
	done

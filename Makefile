SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
MAKEFLAGS += --no-print-directory

export AWS_PROFILE ?= karpenter
export AWS_REGION ?= us-east-1
export CLUSTER_NAME ?= eks-karpenter-demo
export TF_VAR_region := $(AWS_REGION)
export TF_VAR_cluster_name := $(CLUSTER_NAME)

TF := terraform -chdir=terraform
TF_PLAN := tfplan
KUBECONFIG_FILE := .kube/$(CLUSTER_NAME).config
TRIVY_SKIP_DIRS := terraform/.terraform/modules/*/examples

.PHONY: help bootstrap preflight fmt validate lint init plan apply kubeconfig karpenter \
	test test-cleanup test-list destroy verify-clean clean

help: ## List the available targets
	@printf 'Usage: make <target> [SCENARIO=<name>]\n\n'
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-14s %s\n", $$1, $$2}'
	@printf '\nProfile: %s, region: %s, cluster: %s\n' "$(AWS_PROFILE)" "$(AWS_REGION)" "$(CLUSTER_NAME)"

bootstrap: ## Create or verify the S3 state bucket and write terraform/backend.hcl
	./scripts/bootstrap-state.sh

preflight: ## Check tools, AWS identity, region, quotas and the state backend (read-only)
	./scripts/preflight.sh

fmt: ## Format the Terraform code
	$(TF) fmt -recursive

validate: ## Validate the Terraform code without the remote backend
	@if [[ ! -d terraform/.terraform/modules ]]; then $(TF) init -backend=false -input=false >/dev/null; fi
	$(TF) validate

lint: validate ## Run all local checks: fmt, tflint, trivy, checkov, shellcheck and kubeconform
	$(TF) fmt -check -recursive
	tflint --chdir=terraform --config="$(CURDIR)/.tflint.hcl" --init >/dev/null
	tflint --chdir=terraform --config="$(CURDIR)/.tflint.hcl"
	trivy config --quiet --exit-code 1 --skip-dirs '$(TRIVY_SKIP_DIRS)' --skip-files 'terraform/$(TF_PLAN)' terraform
	LOG_LEVEL=ERROR checkov --directory terraform --framework terraform --quiet --compact
	shellcheck -x scripts/*.sh tests/lib.sh tests/scenarios/*/run.sh
	./scripts/validate-manifests.sh

init: ## Initialise Terraform with the S3 backend in terraform/backend.hcl
	@[[ -f terraform/backend.hcl ]] || { echo "terraform/backend.hcl not found. Run make bootstrap first." >&2; exit 1; }
	$(TF) init -backend-config=backend.hcl -input=false

plan: ## Write a saved plan, with API access limited to this workstation's public IP
	@source scripts/lib.sh && check_credential_env && check_aws_identity >/dev/null \
		&& export TF_VAR_endpoint_public_access_cidrs="[\"$$(operator_cidr)\"]" \
		&& echo "EKS API access allowed from $${TF_VAR_endpoint_public_access_cidrs}" \
		&& $(TF) plan -input=false -out=$(TF_PLAN)

apply: ## Apply the saved plan (creates billable AWS resources)
	@[[ -f terraform/$(TF_PLAN) ]] || { echo "No saved plan. Run make plan first." >&2; exit 1; }
	$(TF) apply -input=false $(TF_PLAN)
	rm -f terraform/$(TF_PLAN)

kubeconfig: ## Write .kube/<cluster>.config and add the cluster to ~/.kube/config
	mkdir -p .kube
	aws eks update-kubeconfig --name $(CLUSTER_NAME) --region $(AWS_REGION) --profile $(AWS_PROFILE) \
		--alias $(CLUSTER_NAME) --kubeconfig $(KUBECONFIG_FILE)
	aws eks update-kubeconfig --name $(CLUSTER_NAME) --region $(AWS_REGION) --profile $(AWS_PROFILE) \
		--alias $(CLUSTER_NAME)
	@echo "Use this cluster only: export KUBECONFIG=$(CURDIR)/$(KUBECONFIG_FILE)"

karpenter: ## Apply the default EC2NodeClass and the general NodePool, then dry-run the test manifests
	./scripts/apply-karpenter.sh

test: ## Run one scenario, for example make test SCENARIO=01-provisioning
	@[[ -n "$(SCENARIO)" ]] || { echo "Set SCENARIO. Available: $$(./scripts/run-scenario.sh --list | tr '\n' ' ')" >&2; exit 1; }
	./scripts/run-scenario.sh $(SCENARIO) run

test-cleanup: ## Remove the resources of one scenario, for example after KEEP_RESOURCES=true
	@[[ -n "$(SCENARIO)" ]] || { echo "Set SCENARIO. Available: $$(./scripts/run-scenario.sh --list | tr '\n' ' ')" >&2; exit 1; }
	./scripts/run-scenario.sh $(SCENARIO) cleanup

test-list: ## List the test scenarios
	./scripts/run-scenario.sh --list

destroy: ## Delete workloads and Karpenter nodes, then destroy all Terraform resources
	./scripts/destroy.sh

verify-clean: ## Confirm that no billable resources of the cluster remain (read-only)
	./scripts/verify-clean.sh

clean: ## Remove local generated files: rendered manifests, schemas and saved plans
	rm -rf .rendered .schemas terraform/$(TF_PLAN)

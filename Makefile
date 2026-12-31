SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help
MAKEFLAGS += --no-print-directory

# The deployment comes from config.env. The scripts check it before they reach AWS or the cluster.
TF := terraform -chdir=terraform
TRIVY_SKIP_DIRS := terraform/.terraform/modules/*/examples
CHECKOV ?= checkov
CONFIRM_OPTION = $(if $(CONFIRM),--confirm $(CONFIRM))

.PHONY: help bootstrap preflight fmt validate lint lint-terraform lint-security lint-manifests lint-scripts \
	lint-docs test-guards test-terraform init plan apply kubeconfig karpenter test test-cleanup test-list \
	destroy-preview destroy verify-clean delete-state clean

help: ## List the available targets
	@printf 'Usage: make <target> [SCENARIO=<name>] [CONFIRM=<account>/<region>/<cluster>]\n\n'
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

bootstrap: ## Create or verify the S3 state bucket and write terraform/backend.hcl
	./scripts/bootstrap-state.sh

preflight: ## Check tools, AWS account, region, quotas and the state backend (read-only)
	./scripts/preflight.sh

fmt: ## Format the Terraform code
	$(TF) fmt -recursive

validate: ## Validate the Terraform code without the remote backend
	@if [[ ! -d terraform/.terraform/modules ]]; then $(TF) init -backend=false -input=false -lockfile=readonly >/dev/null; fi
	$(TF) validate

lint: lint-terraform lint-security lint-manifests lint-scripts lint-docs ## Run all static checks, in parallel with make -j

lint-terraform: validate ## Check the Terraform formatting, validate and run tflint
	$(TF) fmt -check -recursive
	tflint --chdir=terraform --config="$(CURDIR)/.tflint.hcl" --init >/dev/null
	tflint --chdir=terraform --config="$(CURDIR)/.tflint.hcl"

lint-security: validate ## Scan the Terraform code with trivy and checkov, and the Git history with gitleaks
	trivy config --quiet --exit-code 1 --skip-dirs '$(TRIVY_SKIP_DIRS)' --skip-files 'terraform/tfplan*' terraform
	LOG_LEVEL=ERROR $(CHECKOV) --directory terraform --framework terraform --quiet --compact
	gitleaks git --no-banner --redact .

lint-manifests: ## Render and validate the Kubernetes manifests and the karpenter chart
	./scripts/validate-manifests.sh

lint-scripts: ## Run shellcheck on all scripts
	shellcheck -x scripts/*.sh tests/lib.sh tests/scenarios/*/run.sh tests/guards/*.sh tests/guards/stubs/*

lint-docs: ## Check the links and anchors in the documentation
	./scripts/check-links.sh

test-guards: ## Test the safety guards offline with stubbed AWS, Kubernetes and Terraform commands
	./tests/guards/run.sh

test-terraform: validate ## Test the Terraform module offline with mocked providers
	$(TF) test

init: ## Initialise Terraform with the state of the deployment in config.env
	./scripts/init.sh

plan: ## Write a saved plan, with EKS API access limited to this workstation's public IP
	./scripts/plan.sh

apply: ## Apply the saved plan (creates billable AWS resources)
	./scripts/apply.sh $(CONFIRM_OPTION)

kubeconfig: ## Verify the cluster and write .kube/<cluster>.config (the default kubeconfig is not changed)
	./scripts/kubeconfig.sh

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

destroy-preview: ## Show what make destroy would delete (read-only)
	./scripts/destroy.sh --preview

destroy: ## Delete workloads and Karpenter nodes, then destroy all Terraform resources
	./scripts/destroy.sh $(CONFIRM_OPTION)

verify-clean: ## Confirm that no resources of the deployment remain (read-only)
	./scripts/verify-clean.sh

delete-state: ## Back up and delete the Terraform state of a destroyed deployment
	./scripts/delete-state.sh $(CONFIRM_OPTION)

clean: ## Remove local generated files: rendered manifests, schemas and saved plans
	rm -rf .rendered .schemas terraform/tfplan terraform/tfplan.record terraform/tfplan.destroy

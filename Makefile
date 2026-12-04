# LLM & AI agent platform on AWS - every task, local or in CI (.github/workflows call these targets too).
#
#   make help                      list the targets, by section
#   make deploy ENV=dev            all phases in order (1 -> 7), one image TAG for the whole run
#   make deploy-phase-N ENV=dev    one phase: 1 API + Bedrock, 2 LiteLLM gateway, 3 vLLM on GPU (if enabled),
#                                  4 RAG + agent, 5 security, 6 cost, 7 observability
#   make verify-phaseN ENV=dev     the phase's checks (report in reports/)
#   make destroy-phase-N ENV=dev   remove one phase (and what is built on it); make destroy removes everything
#   make docs-serve                browse the documentation site locally (docs/, mkdocs.yml)
#
# Each deploy-phase builds what it needs (images, Lambda zips), applies its part of the Terraform platform module
# (infra/platform) and runs its post-deploy steps. Phase 8 (CI/CD) is the pipeline itself: see docs/cicd.md.
# On Windows, run from Git Bash or WSL (needs make, terraform, aws, docker with buildx, python3, pip3).

# ======================================================================================================= settings

ENV      ?= dev
TF_DIR   := infra/envs/$(ENV)
# Region of the deployment (must match infra/envs/<env>/terraform.tfvars). Image targets derive the ECR registry
# from the AWS account and this region, so they also work before any Terraform output exists (fresh environment).
REGION   ?= $(shell aws configure get region 2>/dev/null || echo us-east-1)
# Evaluated ONCE per make run (:=), and exported to the phase sub-makes, so one run uses one tag everywhere.
ifndef TAG
TAG := $(shell git rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)
endif
export TAG

API_DIR    := services/api
GW_DIR     := gateway
AGENT_DIR  := services/agent
INGEST_DIR := services/ingestion
TOOLS_DIR  := services/mock-tools
SYNC_DIR   := services/model-weights-sync

PLATFORM     ?= linux/amd64# image platform of the API and gateway (the agent is always arm64)
VLLM_TAG     ?= v0.31.0
HF_MODEL     ?= Qwen/Qwen3-8B
OTEL_VERSION ?= v0.47.0

OUT        = terraform -chdir=$(TF_DIR) output -raw
TF_APPLY   = terraform -chdir=$(TF_DIR) apply -auto-approve -input=false
TF_APPLY_ASK = terraform -chdir=$(TF_DIR) apply -input=false
TF_DESTROY = terraform -chdir=$(TF_DIR) destroy -input=false
# Every resource lives in the platform module (infra/platform), so targeted applies/destroys address it there.
TFM       := module.platform.
# S3 backend settings (infra/envs/<env>/backend.hcl, written by make ci-bootstrap; CI passes them as flags)
BACKEND_CONFIG = $(if $(wildcard $(TF_DIR)/backend.hcl),-backend-config=backend.hcl,)
BUILD_DIR := $(TF_DIR)/.build
# Image tags actually pushed, read automatically by Terraform (git-ignored). Each image build updates its line,
# so every apply - per phase, full, or a plain `make apply` - runs the images that exist in ECR.
TAGS_FILE := $(TF_DIR)/images.auto.tfvars

.DEFAULT_GOAL := help

# ======================================================================================================= helpers

# $(call banner,<phase>,<title>)
define banner
	@echo ""
	@echo "=================================================================================="
	@echo " Phase $(1): $(2)   [env=$(ENV), tag=$(TAG)]"
	@echo "=================================================================================="
endef

# $(call wait_stable,<cluster output>,<service output>)
define wait_stable
	@echo ">> waiting for $$($(OUT) $(2)) to be stable"
	aws ecs wait services-stable --cluster $$($(OUT) $(1)) --services $$($(OUT) $(2))
endef

# $(call set_image_tag,<variable>,<tag>): record the pushed tag for Terraform
define set_image_tag
	@f="$(TAGS_FILE)"; touch "$$f"; grep -v '^$(1) ' "$$f" > "$$f.tmp" || true; \
		echo '$(1) = "$(2)"' >> "$$f.tmp"; mv "$$f.tmp" "$$f"; echo ">> recorded $(1) = \"$(2)\" in $$f"
endef

# $(call flag_on,<terraform variable>,<default true|false>): "true" if the variable is enabled in terraform.tfvars
flag_on = $(shell v=$$(sed -n 's/^[[:space:]]*$(1)[[:space:]]*=[[:space:]]*\([a-z]*\).*/\1/p' $(TF_DIR)/terraform.tfvars 2>/dev/null | tail -1); echo $${v:-$(2)})

# ECR registry of the current AWS account (repository names match the Terraform module names).
define ecr_login
	$(eval REGISTRY := $(shell aws sts get-caller-identity --query Account --output text).dkr.ecr.$(REGION).amazonaws.com)
	@case "$(REGISTRY)" in .*) echo "AWS CLI not logged in (no account id): run aws sso login / aws configure"; exit 1;; esac
	aws ecr get-login-password --region $(REGION) | docker login --username AWS --password-stdin $(REGISTRY)
endef

# $(call gateway_task,<command>): run a command in a one-off task of the gateway's task definition (same image,
# secrets and network), against the gateway's ALB (LITELLM_URL). Works where ECS Exec doesn't (prod, CI); exits
# with the command's exit code and prints its log.
define gateway_task
	@CLUSTER=$$($(OUT) gateway_cluster_name); SERVICE=$$($(OUT) gateway_service_name); \
	NET=$$(aws ecs describe-services --cluster $$CLUSTER --services $$SERVICE --query 'services[0].networkConfiguration' --output json); \
	TD=$$(aws ecs describe-services --cluster $$CLUSTER --services $$SERVICE --query 'services[0].taskDefinition' --output text); \
	OVR=$$(python3 -c "import json,shlex,sys; print(json.dumps({'containerOverrides': [{'name': 'litellm', 'command': shlex.split(sys.argv[1]), 'environment': [{'name': 'LITELLM_URL', 'value': sys.argv[2]}]}]}))" "$(1)" "$$($(OUT) gateway_url)"); \
	TASK=$$(aws ecs run-task --cluster $$CLUSTER --task-definition $$TD --launch-type FARGATE --network-configuration "$$NET" \
		--overrides "$$OVR" --started-by make-gateway-task --query 'tasks[0].taskArn' --output text) || exit 1; \
	echo ">> one-off gateway task $${TASK##*/}: $(1)"; aws ecs wait tasks-stopped --cluster $$CLUSTER --tasks $$TASK; \
	aws logs get-log-events --log-group-name $$($(OUT) gateway_log_group_name) --log-stream-name "litellm/litellm/$${TASK##*/}" \
		--start-from-head --query 'events[].message' --output text 2>/dev/null | tr '\t' '\n' | grep -v '"event": "db_auth"' | tail -40; \
	RC=$$(aws ecs describe-tasks --cluster $$CLUSTER --tasks $$TASK --query 'tasks[0].containers[?name==`litellm`].exitCode | [0]' --output text); \
	echo ">> exit code $$RC"; [ "$$RC" = "0" ]
endef

# $(call gateway_exec,<command>): run a command inside a RUNNING gateway task through ECS Exec (interactive; needs
# the session-manager-plugin). dev only: ECS Exec is off in prod. For long-running tools that print as they go.
define gateway_exec
	CLUSTER=$$($(OUT) gateway_cluster_name); \
	TASK=$$(aws ecs list-tasks --cluster $$CLUSTER --service-name $$($(OUT) gateway_service_name) \
		--query 'taskArns[0]' --output text); \
	aws ecs execute-command --cluster $$CLUSTER --task $$TASK --container litellm --interactive --command "$(1)"
endef

AGENTCORE_ENI_HINT = echo; echo "If it stopped on a network interface of type agentic_ai: AgentCore keeps its VPC network"; \
	echo "interfaces up to 8 h after the runtime is deleted. Run the same command again later."

.PHONY: help
help: ## Show the targets, by section
	@awk 'BEGIN {FS = ":.*?## "} /^##@ / {printf "\n\033[1m%s\033[0m\n", substr($$0, 5)} \
		/^[a-zA-Z0-9_-]+:.*?## / {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

##@ Deploy (one phase, or all)

.PHONY: deploy deploy-phase-1 deploy-phase-2 deploy-phase-3 deploy-phase-4 deploy-phase-5 deploy-phase-6 deploy-phase-7 check-image-tags
deploy: ## Deploy ALL phases in order (1 -> 7) with one image TAG
	@echo ">> full deployment of $(ENV) with tag $(TAG)"
	$(MAKE) deploy-phase-1
	$(MAKE) deploy-phase-2
	$(MAKE) deploy-phase-3
	$(MAKE) deploy-phase-4
	$(MAKE) deploy-phase-5
	$(MAKE) deploy-phase-6
	$(MAKE) deploy-phase-7
	@echo ""
	@echo ">> all phases deployed. Verify (separately): make verify-phase1 ... verify-phase7 ENV=$(ENV)"

deploy-phase-1: ## Phase 1 - LLM serving basics and Bedrock: VPC + endpoints, FastAPI service on Fargate (API image)
	$(call banner,1,LLM serving basics and Bedrock)
	$(TF_APPLY) -target=$(TFM)module.network -target=$(TFM)module.llm_service.aws_ecr_repository.this
	$(MAKE) api-image
	$(MAKE) otel-image
	$(TF_APPLY) -target=$(TFM)module.network -target=$(TFM)module.llm_service
	$(call wait_stable,cluster_name,service_name)
	$(MAKE) tf-outputs
	@echo ">> Phase 1 done. Check (separately): make verify-phase1 ENV=$(ENV)"

deploy-phase-2: ## Phase 2 - Model gateway: LiteLLM on Fargate, RDS (keys, budgets), Redis (cache, limits), tenant keys
	$(call banner,2,Model gateway: LiteLLM - tenant keys - budgets - cache)
	$(TF_APPLY) -target=$(TFM)module.gateway.aws_ecr_repository.this
	$(MAKE) gateway-image
	@# module.network too: the tasks reach Secrets Manager/ECR/Logs only through its VPC endpoints (no NAT)
	$(TF_APPLY) -target=$(TFM)module.network -target=$(TFM)module.gateway -target=$(TFM)module.gateway_db -target=$(TFM)module.gateway_redis \
		-target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_db -target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_redis \
		-target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_own_alb
	$(call wait_stable,gateway_cluster_name,gateway_service_name)
	$(MAKE) gateway-tenants
	$(MAKE) tf-outputs
	@echo ">> Phase 2 done. Check (separately): make verify-phase2 ENV=$(ENV)"

deploy-phase-3: ## Phase 3 - Self-hosted inference on GPU: vLLM on ECS/EC2 (skipped unless enable_gpu_inference = true)
	$(call banner,3,Self-hosted inference on GPU (vLLM))
	@if [ "$(call flag_on,enable_gpu_inference,false)" != "true" ]; then \
		echo ">> skipped: enable_gpu_inference = false in $(TF_DIR)/terraform.tfvars (the private route falls back to fast)"; \
	else \
		$(MAKE) gpu-bootstrap TF_APPLY_FLAGS=-auto-approve && \
		$(MAKE) gpu-images && \
		{ aws s3 ls "$$($(OUT) gpu_weights_s3_uri)" >/dev/null 2>&1 || $(MAKE) gpu-weights; } && \
		$(TF_APPLY) -target=$(TFM)module.gpu_inference -target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_vllm && \
		$(MAKE) tf-outputs && \
		echo ">> Phase 3 done (GPU tier follows its schedule; start now: make gpu-on). Check (separately): make verify-phase3 ENV=$(ENV)"; \
	fi

deploy-phase-4: ## Phase 4 - RAG and the agent: ingestion, tool Lambdas, LangGraph agent on Fargate + AgentCore, KB upload
	$(call banner,4,RAG and the agent (Fargate + AgentCore))
	@if [ "$(call flag_on,enable_agent,true)" != "true" ]; then \
		echo ">> skipped: enable_agent = false in $(TF_DIR)/terraform.tfvars"; exit 0; fi; \
	$(MAKE) ingestion-package tools-package && \
	for z in $(BUILD_DIR)/ingestion.zip $(BUILD_DIR)/tools.zip; do \
		test -s "$$z" || { echo "missing $$z: the packaging step above did not produce it (check its output)"; exit 1; }; \
		echo ">> package ok: $$z ($$(wc -c < "$$z") bytes)"; done && \
	$(TF_APPLY) -target='$(TFM)module.agent[0].aws_ecr_repository.this' && \
	$(MAKE) agent-image && \
	$(TF_APPLY) -target=$(TFM)module.rag_ingestion -target=$(TFM)module.mock_tools -target=$(TFM)module.agent -target=$(TFM)module.agentcore \
		-target=$(TFM)aws_vpc_security_group_egress_rule.agent_to_db -target=$(TFM)aws_vpc_security_group_egress_rule.agent_to_llm_gateway && \
	echo ">> waiting for the agent service to be stable" && \
	aws ecs wait services-stable --cluster $$($(OUT) agent_cluster_name) --services $$($(OUT) agent_service_name) && \
	$(MAKE) gateway-tenants && \
	$(MAKE) kb-upload && \
	$(MAKE) tf-outputs && \
	echo ">> Phase 4 done. Check (separately): make verify-phase4 ENV=$(ENV)"

deploy-phase-5: check-image-tags ## Phase 5 - Security: KMS, CloudTrail, GuardDuty, Cognito, API Gateway, WAF, guardrail (full apply)
	$(call banner,5,Security)
	@echo ">> full apply: security baseline, Cognito, API Gateway, WAF, guardrail, and anything earlier phases left"
	$(TF_APPLY)
	$(call wait_stable,cluster_name,service_name)
	$(call wait_stable,gateway_cluster_name,gateway_service_name)
	@if [ "$(call flag_on,enable_agent,true)" = "true" ]; then \
		echo ">> waiting for the agent service to be stable"; \
		aws ecs wait services-stable --cluster $$($(OUT) agent_cluster_name) --services $$($(OUT) agent_service_name); fi
	@echo ">> Phase 5 done. API: $$($(OUT) api_url)"
	@echo "   Create a user:  make cognito-user ENV=$(ENV) EMAIL=you@example.com GROUP=approvers"
	@echo "   Check (separately): make verify-phase5 ENV=$(ENV)"

deploy-phase-6: ## Phase 6 - Cost engineering: per-request cost logging in the gateway (new image) + per-tenant cost dashboard
	$(call banner,6,Cost engineering)
	@echo ">> gateway image with cost_logger.py, model prices (config.yaml), benchmark and phase6_test.py"
	$(MAKE) gateway-image
	$(TF_APPLY) -target=$(TFM)module.gateway -target=$(TFM)module.cost_dashboard
	$(call wait_stable,gateway_cluster_name,gateway_service_name)
	$(MAKE) tf-outputs
	@echo ">> Phase 6 done. Dashboard: $$($(OUT) cost_dashboard_url)"
	@echo "   Check (separately): make verify-phase6 ENV=$(ENV)"
	@echo "   Benchmark (separately, ~15 min; make gpu-on first to include vLLM): make cost-benchmark ENV=$(ENV)"

deploy-phase-7: ## Phase 7 - Observability: traces (X-Ray), ops dashboard + alarms, k6 runner; rebuilds API/gateway/agent images
	$(call banner,7,Observability - evaluation - reliability)
	$(MAKE) otel-image
	$(MAKE) loadtest-image
	@echo ">> service images with OpenTelemetry (API, gateway, agent)"
	$(MAKE) api-image
	$(MAKE) gateway-image
	@if [ "$(call flag_on,enable_agent,true)" = "true" ]; then $(MAKE) agent-image; fi
	@echo ">> full apply: xray endpoint, collector sidecars, Lambda tracing, ops dashboard + alarms, load test runner"
	$(TF_APPLY)
	$(call wait_stable,cluster_name,service_name)
	$(call wait_stable,gateway_cluster_name,gateway_service_name)
	@if [ "$(call flag_on,enable_agent,true)" = "true" ]; then \
		echo ">> waiting for the agent service to be stable"; \
		aws ecs wait services-stable --cluster $$($(OUT) agent_cluster_name) --services $$($(OUT) agent_service_name); fi
	$(MAKE) tf-outputs
	@echo ">> Phase 7 done. Ops dashboard: $$($(OUT) ops_dashboard_url)"
	@echo "   Check (separately): make verify-phase7 ENV=$(ENV)"
	@echo "   Evals (~5 min, ~\$$0.30): make evals ENV=$(ENV)      Load test (~11 min, ~\$$4): make loadtest ENV=$(ENV) PROFILE=load"

check-image-tags: ## Fail early if an image tag the full apply needs was never recorded
	@for v in image_tag gateway_image_tag $(if $(filter true,$(call flag_on,enable_agent,true)),agent_image_tag); do \
		grep -q "^$$v " "$(TAGS_FILE)" 2>/dev/null || { echo "no $$v in $(TAGS_FILE): run the earlier phases (make deploy) or make images first"; exit 1; }; \
	done; echo ">> image tags: $$(tr '\n' ' ' < $(TAGS_FILE))"

##@ Build: images and Lambda packages

.PHONY: images api-image gateway-image agent-image loadtest-image otel-image ingestion-package tools-package
images: api-image gateway-image agent-image loadtest-image otel-image ## Build + push every image of ENV with TAG (and record the tags)

api-image: ## Build + push the API image (Phase 1) with TAG
	$(ecr_login)
	docker buildx build --platform $(PLATFORM) -t $(REGISTRY)/llm-api-$(ENV):$(TAG) --push $(API_DIR)
	$(call set_image_tag,image_tag,$(TAG))

gateway-image: ## Build + push the LiteLLM gateway image (Phase 2) with TAG
	$(ecr_login)
	docker buildx build --platform $(PLATFORM) -t $(REGISTRY)/llm-gw-$(ENV):$(TAG) --push $(GW_DIR)
	$(call set_image_tag,gateway_image_tag,$(TAG))

agent-image: ## Build + push the agent image (Phase 4) for linux/arm64 (Fargate ARM64 and AgentCore) with TAG and latest
	$(ecr_login)
	$(eval AGENT_REPO := $(REGISTRY)/agent-$(ENV))
	@echo "agent image tag: $(TAG)"
	# --provenance/--sbom off: push a plain single-arch manifest, not an OCI index with attestations
	docker buildx build --platform linux/arm64 --provenance=false --sbom=false \
		-t $(AGENT_REPO):$(TAG) -t $(AGENT_REPO):latest --push $(AGENT_DIR)
	$(call set_image_tag,agent_image_tag,$(TAG))

loadtest-image: ## Build + push the k6 load test image (loadtests/k6) with TAG
	$(TF_APPLY) -target=$(TFM)module.loadtest.aws_ecr_repository.this
	$(ecr_login)
	docker buildx build --platform linux/amd64 --provenance=false --sbom=false \
		-t $(REGISTRY)/loadtest-$(ENV):$(TAG) --push loadtests/k6
	$(call set_image_tag,loadtest_image_tag,$(TAG))

otel-image: ## Mirror the ADOT collector image (multi-arch) from public ECR into this account's ECR (OTEL_VERSION)
	$(TF_APPLY) -target=$(TFM)aws_ecr_repository.otel_collector
	$(ecr_login)
	@aws ecr describe-images --repository-name otel-collector-$(ENV) --image-ids imageTag=$(OTEL_VERSION) >/dev/null 2>&1 \
		&& echo ">> otel-collector-$(ENV):$(OTEL_VERSION) already in ECR" \
		|| docker buildx imagetools create --tag $(REGISTRY)/otel-collector-$(ENV):$(OTEL_VERSION) \
			public.ecr.aws/aws-observability/aws-otel-collector:$(OTEL_VERSION)
	$(call set_image_tag,otel_collector_tag,$(OTEL_VERSION))

ingestion-package: ## Build the ingestion + DB bootstrap Lambda zip (code + Linux arm64 / Python 3.13 wheels)
	rm -rf $(BUILD_DIR)/ingestion && mkdir -p $(BUILD_DIR)/ingestion
	pip3 install -q -r $(INGEST_DIR)/requirements.txt -t $(BUILD_DIR)/ingestion \
		--platform manylinux_2_28_aarch64 --platform manylinux2014_aarch64 --python-version 3.13 --implementation cp --only-binary=:all:
	cp -r $(INGEST_DIR)/handler.py $(INGEST_DIR)/bootstrap.py $(INGEST_DIR)/ingestion $(BUILD_DIR)/ingestion/
	cd $(BUILD_DIR)/ingestion && python3 -c "import os,zipfile; z=zipfile.ZipFile('../ingestion.zip','w',zipfile.ZIP_DEFLATED); [z.write(os.path.join(r,f), os.path.relpath(os.path.join(r,f))) for r,_,fs in os.walk('.') for f in fs if '__pycache__' not in r]; z.close()"
	@echo "built $(BUILD_DIR)/ingestion.zip"

tools-package: ## Build the tool Lambdas' zip (handler + mock_tools + psycopg arm64 wheels for search_docs)
	rm -rf $(BUILD_DIR)/tools && mkdir -p $(BUILD_DIR)/tools
	pip3 install -q "psycopg[binary]==3.3.9" -t $(BUILD_DIR)/tools \
		--platform manylinux_2_28_aarch64 --platform manylinux2014_aarch64 --python-version 3.13 --implementation cp --only-binary=:all:
	cp -r $(TOOLS_DIR)/handler.py $(TOOLS_DIR)/seed.py $(TOOLS_DIR)/mock_tools $(BUILD_DIR)/tools/
	cd $(BUILD_DIR)/tools && python3 -c "import os,zipfile; z=zipfile.ZipFile('../tools.zip','w',zipfile.ZIP_DEFLATED); [z.write(os.path.join(r,f), os.path.relpath(os.path.join(r,f))) for r,_,fs in os.walk('.') for f in fs if '__pycache__' not in r]; z.close()"
	@echo "built $(BUILD_DIR)/tools.zip"

##@ Terraform

.PHONY: init plan apply tf-outputs ecr-repos fmt fmt-check validate
init: ## terraform init for ENV (add -upgrade after new modules/providers: make init INIT_FLAGS=-upgrade)
	terraform -chdir=$(TF_DIR) init $(BACKEND_CONFIG) $(INIT_FLAGS)

plan: ## terraform plan for ENV (uses the recorded image tags)
	terraform -chdir=$(TF_DIR) plan

apply: ## terraform apply for ENV (uses the recorded image tags; asks for confirmation)
	terraform -chdir=$(TF_DIR) apply

tf-outputs: ## Re-record all Terraform outputs (a targeted apply only updates outputs tied to its targets)
	@echo ">> refreshing Terraform outputs"
	@terraform -chdir=$(TF_DIR) apply -refresh-only -auto-approve -input=false >/dev/null && echo ">> outputs up to date"

ecr-repos: ## Phase 8: create every ECR repository of ENV (CI pushes images before the first full apply)
	$(TF_APPLY) -target=$(TFM)module.llm_service.aws_ecr_repository.this -target=$(TFM)module.gateway.aws_ecr_repository.this \
		-target='$(TFM)module.agent[0].aws_ecr_repository.this' -target=$(TFM)aws_ecr_repository.otel_collector \
		-target=$(TFM)module.loadtest.aws_ecr_repository.this

fmt: ## Format all Terraform files
	terraform fmt -recursive infra

fmt-check: ## Check Terraform formatting (CI)
	terraform fmt -recursive -check infra

validate: ## Validate every root (environments + bootstrap) without touching AWS state
	@for dir in infra/envs/*/ infra/bootstrap/; do \
		echo ">> validate $$dir"; \
		terraform -chdir=$$dir init -backend=false -input=false >/dev/null && \
		terraform -chdir=$$dir validate || exit 1; \
	done

##@ Destroy

# All phases share one Terraform state, so a phase can only be removed together with what is built on it:
#   destroy-phase-1  phases 4, 3, 2 first, then the API service and the VPC (with API Gateway and WAF on top of
#                    them). Only the stand-alone Phase 5 parts remain (KMS, audit bucket, Cognito, guardrail).
#   destroy-phase-2  phases 4 and 3 first, then the gateway, its database (all keys/spend), Redis and secrets.
#   destroy-phase-3  GPU tier (vLLM, weights bucket, its ECR repos); the gateway's "private" route falls back to
#                    "fast" (new gateway task definition). Applies enable_gpu_inference=false for this run only.
#   destroy-phase-4  RAG ingestion, tool Lambdas, agent, AgentCore (+ their DB rules, VPC endpoints, API Gateway
#                    routes, WAF association). Applies enable_agent=false for this run only.
#   destroy-phase-5  WAF, CloudTrail, Bedrock invocation logging, GuardDuty. Keeps the KMS key, audit bucket,
#                    Cognito, API Gateway and the guardrail: phases 1, 2 and 4 are wired to them.
#   destroy-phase-6  cost dashboard, metric filters and tenant cost alarms (cost logging stays in the gateway image).
#   destroy-phase-7  ops dashboard, alarms, k6 runner; collector sidecars and the xray endpoint (enable_tracing=false
#                    for this run; services restart without the sidecar).
# Each one shows the plan and asks before changing anything. terraform.tfvars is not changed: the matching
# deploy-phase-N (or make deploy) brings the phase back.
.PHONY: destroy destroy-finish destroy-phase-1 destroy-phase-2 destroy-phase-3 destroy-phase-4 destroy-phase-5 destroy-phase-6 destroy-phase-7
destroy: ## Tear down ALL phases of ENV (one phase only: make destroy-phase-N)
	terraform -chdir=$(TF_DIR) destroy || { \
		echo; echo "If the error says a network interface of type agentic_ai is in use: AgentCore releases its VPC"; \
		echo "network interfaces up to 8 h after the runtime is deleted. Everything else is gone; run"; \
		echo "'make destroy-finish ENV=$(ENV)' later to remove the remaining security group / subnets / VPC."; exit 1; }

destroy-finish: ## After 'destroy' stopped on AgentCore network interfaces: check + retry the destroy
	@N=$$(aws ec2 describe-network-interfaces --filters Name=interface-type,Values=agentic_ai \
		--query 'length(NetworkInterfaces)' --output text); \
	if [ "$$N" != "0" ]; then \
		aws ec2 describe-network-interfaces --filters Name=interface-type,Values=agentic_ai \
			--query 'NetworkInterfaces[].[NetworkInterfaceId,Status,SubnetId]' --output table; \
		echo "$$N AgentCore network interface(s) still present: try again later (up to 8 h after the runtime was deleted)."; exit 1; \
	fi; \
	echo "No AgentCore network interfaces left: finishing the destroy."; \
	terraform -chdir=$(TF_DIR) destroy

destroy-phase-1: ## Destroy Phase 1 (after phases 4, 3, 2): API service and the VPC; stand-alone Phase 5 parts stay
	$(MAKE) destroy-phase-2
	$(call banner,1,DESTROY - API service and network)
	$(TF_DESTROY) -var enable_agent=false -var enable_gpu_inference=false \
		-target=$(TFM)module.llm_service -target=$(TFM)module.network \
		|| { $(AGENTCORE_ENI_HINT); exit 1; }
	@echo ">> Phase 1 removed. Left: KMS key, audit bucket, Cognito, guardrail (make destroy removes everything)."

destroy-phase-2: ## Destroy Phase 2 (after phases 4 and 3): LiteLLM gateway, its database, Redis and secrets
	$(MAKE) destroy-phase-4
	$(MAKE) destroy-phase-3
	$(call banner,2,DESTROY - model gateway)
	@echo ">> this deletes the gateway database: virtual keys, teams, budgets and spend history"
	$(TF_DESTROY) -var enable_agent=false -var enable_gpu_inference=false \
		-target=$(TFM)module.gateway -target=$(TFM)module.gateway_db -target=$(TFM)module.gateway_redis \
		-target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_db -target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_redis \
		-target=$(TFM)aws_secretsmanager_secret.litellm_master_key -target=$(TFM)random_password.litellm_master_key \
		-target=$(TFM)aws_secretsmanager_secret.gateway_db_password -target=$(TFM)random_password.gateway_db \
		-target=$(TFM)aws_secretsmanager_secret.gateway_redis_auth -target=$(TFM)random_password.gateway_redis_auth \
		-target=$(TFM)aws_secretsmanager_secret.vllm_api_key -target=$(TFM)random_password.vllm_api_key
	@echo ">> Phase 2 removed. Bring it back: make deploy-phase-2 ENV=$(ENV)"

destroy-phase-3: ## Destroy Phase 3: GPU tier (vLLM on ECS/EC2, weights bucket, its ECR repos); gateway falls back to "fast"
	$(call banner,3,DESTROY - self-hosted inference on GPU)
	$(TF_APPLY_ASK) -var enable_gpu_inference=false \
		-target=$(TFM)module.gpu_inference -target=$(TFM)aws_vpc_security_group_egress_rule.gateway_to_vllm \
		-target=$(TFM)module.gateway.aws_ecs_task_definition.this -target=$(TFM)module.gateway.aws_ecs_service.this \
		-target=$(TFM)module.network.aws_vpc_endpoint.interface
	@echo ">> Phase 3 removed (model weights too: deploy-phase-3 uploads them again). Bring it back: make deploy-phase-3 ENV=$(ENV)"

destroy-phase-4: ## Destroy Phase 4: RAG ingestion, tool Lambdas, agent (Fargate + AgentCore) and their wiring
	$(call banner,4,DESTROY - RAG and the agent)
	$(TF_APPLY_ASK) -var enable_agent=false \
		-target=$(TFM)module.rag_ingestion -target=$(TFM)module.mock_tools -target=$(TFM)module.agent -target=$(TFM)module.agentcore \
		-target=$(TFM)aws_vpc_security_group_egress_rule.agent_to_db -target=$(TFM)aws_vpc_security_group_egress_rule.agent_to_llm_gateway \
		-target=$(TFM)module.gateway_db.aws_vpc_security_group_ingress_rule.clients \
		-target=$(TFM)module.network.aws_vpc_endpoint.interface \
		-target=$(TFM)module.api_edge.aws_apigatewayv2_route.this -target=$(TFM)module.api_edge.aws_apigatewayv2_integration.backend \
		-target=$(TFM)module.api_edge.aws_vpc_security_group_egress_rule.to_backends \
		-target=$(TFM)module.waf.aws_wafv2_web_acl_association.this \
		-target=$(TFM)module.security.aws_cloudtrail.this \
		|| { $(AGENTCORE_ENI_HINT); exit 1; }
	@echo ">> Phase 4 removed (the KB documents bucket too). Bring it back: make deploy-phase-4 ENV=$(ENV)"

destroy-phase-5: ## Destroy Phase 5 extras: WAF, CloudTrail, Bedrock invocation logs, GuardDuty (keeps KMS, Cognito, API Gateway, guardrail)
	$(call banner,5,DESTROY - WAF / CloudTrail / invocation logging / GuardDuty)
	$(TF_DESTROY) -target=$(TFM)module.waf \
		-target=$(TFM)module.security.aws_cloudtrail.this \
		-target=$(TFM)module.security.aws_bedrock_model_invocation_logging_configuration.this \
		-target=$(TFM)module.security.aws_guardduty_detector_feature.this \
		-target=$(TFM)module.security.aws_guardduty_detector.this
	@echo ">> Phase 5 extras removed. Bring them back: make deploy-phase-5 ENV=$(ENV)"

destroy-phase-6: ## Destroy Phase 6: cost dashboard, metric filters, tenant cost alarms (the gateway keeps logging llm_cost lines)
	$(call banner,6,DESTROY - cost dashboard)
	$(TF_DESTROY) -target=$(TFM)module.cost_dashboard
	@echo ">> Phase 6 dashboard removed. Bring it back: make deploy-phase-6 ENV=$(ENV)"

destroy-phase-7: ## Destroy Phase 7: ops dashboard + alarms, load test runner, collector sidecars + xray endpoint (Lambda tracing stays)
	$(call banner,7,DESTROY - observability)
	$(TF_APPLY_ASK) -var enable_tracing=false \
		-target=$(TFM)module.llm_service -target=$(TFM)module.gateway -target=$(TFM)module.agent -target=$(TFM)module.network.aws_vpc_endpoint.interface
	$(TF_DESTROY) -target=$(TFM)module.observability -target=$(TFM)module.loadtest -target=$(TFM)aws_ecr_repository.otel_collector
	@echo ">> Phase 7 removed. Bring it back: make deploy-phase-7 ENV=$(ENV)"

##@ Tests and lint (no AWS needed)

.PHONY: install test lint gateway-test gpu-test agent-test ingestion-test mock-tools-test
install: ## Install every test and lint dependency
	pip3 install -r $(API_DIR)/requirements-dev.txt -r $(GW_DIR)/requirements-dev.txt -r $(SYNC_DIR)/requirements-dev.txt \
		-r $(AGENT_DIR)/requirements-dev.txt -r $(INGEST_DIR)/requirements-dev.txt -r $(TOOLS_DIR)/requirements-dev.txt \
		pyyaml ruff

test: gateway-test gpu-test agent-test ingestion-test mock-tools-test ## Run every unit test (what ci.yml runs)
	cd $(API_DIR) && python -m pytest -q
	python -m pytest -q evals/agent evals/redteam evals/benchmark evals/test_gate.py

lint: ## ruff (ruff.toml: real bugs only, not style)
	ruff check .

gateway-test: ## Static checks on gateway/config.yaml + tenant provisioning
	python -m pytest -q $(GW_DIR)/tests

gpu-test: ## weights-sync tests (in-memory S3 via moto)
	cd $(SYNC_DIR) && python -m pytest -q

agent-test: ## LangGraph agent tests (scripted model, in-memory checkpoints, fake tools)
	cd $(AGENT_DIR) && python -m pytest -q

ingestion-test: ## Chunking / embedding / ingestion handler tests (S3 in moto)
	cd $(INGEST_DIR) && python -m pytest -q

mock-tools-test: ## Tool Lambda tests (validation, DynamoDB in moto)
	cd $(TOOLS_DIR) && python -m pytest -q

##@ Documentation (MkDocs Material site from docs/; mkdocs.yml at the repo root)

.PHONY: docs-install docs-serve docs-build
docs-install: ## Install the documentation toolchain (docs/requirements.txt)
	pip3 install -r docs/requirements.txt

docs-serve: ## Preview the documentation site with live reload on http://127.0.0.1:8000
	mkdocs serve

docs-build: ## Build the site into site/ and fail on broken links or nav entries (what CI should run)
	mkdocs build --strict

##@ Phase 1: API on Fargate + Bedrock

.PHONY: url logs verify-phase1
url: ## Print the internal service URL for ENV
	@$(OUT) service_url; echo

logs: ## Tail the API logs for ENV
	aws logs tail $$($(OUT) log_group_name) --follow

verify-phase1: ## Phase 1 check: network, API service, Bedrock
	ENV=$(ENV) scripts/verify_phase1.sh

##@ Phase 2: LiteLLM gateway (tenants, budgets, cache)

.PHONY: gateway-url gateway-key gateway-tenant-key gateway-tenants gateway-tenants-plan gateway-tenants-exec gateway-spend gateway-smoke gateway-logs verify-phase2
gateway-url: ## Print the internal gateway URL for ENV
	@$(OUT) gateway_url; echo

gateway-key: ## Print the gateway master key (admin key: don't paste it into apps)
	@aws secretsmanager get-secret-value --query SecretString --output text \
		--secret-id $$($(OUT) gateway_master_key_secret_arn)

gateway-tenant-key: ## Print a tenant key: make gateway-tenant-key TENANT=acme ALIAS=acme-prod
	@aws secretsmanager get-secret-value --query SecretString --output text \
		--secret-id "$$($(OUT) tenant_secret_prefix)$(TENANT)/$(ALIAS)"

gateway-tenants: ## Create/update tenants (teams) and virtual keys; new keys go to Secrets Manager (one-off task)
	$(call gateway_task,python3 /app/tenants/provision_tenants.py)

gateway-tenants-plan: ## Dry run: show team/key changes from gateway/tenants/tenants.yaml (in the deployed image)
	$(call gateway_task,python3 /app/tenants/provision_tenants.py --dry-run)

gateway-spend: ## Spend vs budget per tenant and key
	$(call gateway_task,python3 /app/tenants/provision_tenants.py --report)

gateway-smoke: ## Run gateway/smoke_test.py against the gateway (one-off task)
	$(call gateway_task,python3 /app/smoke_test.py --url $$($(OUT) gateway_url))

gateway-tenants-exec: ## Same as gateway-tenants, through ECS Exec into a running task (dev only: exec is off in prod)
	$(call gateway_exec,python3 /app/tenants/provision_tenants.py)

gateway-logs: ## Tail the gateway logs for ENV
	aws logs tail $$($(OUT) gateway_log_group_name) --follow

verify-phase2: ## Phase 2 check: gateway, tenants, budgets, cache, rate limits + failover (SKIP_FAILOVER=1 to skip)
	ENV=$(ENV) scripts/verify_phase2.sh

##@ Phase 3: self-hosted vLLM on GPU

# gpu-bootstrap: Phase 3 only. Creates the vLLM / weights-sync ECR repositories and the weights S3 bucket, which
# must exist before `gpu-images` and `gpu-weights` can upload to them. deploy-phase-3 calls it automatically
# (when enable_gpu_inference = true); run it by hand only to pre-stage images/weights (~27 GB) before enabling
# the GPU tier. Creates no GPU instances.
.PHONY: gpu-bootstrap gpu-images gpu-weights gpu-on gpu-off gpu-status gpu-logs verify-phase3
gpu-bootstrap: ## Phase 3 prep: vLLM/weights-sync ECR repos + weights bucket (called by deploy-phase-3)
	terraform -chdir=$(TF_DIR) apply $(TF_APPLY_FLAGS) \
		-target='$(TFM)module.gpu_inference[0].aws_ecr_repository.vllm' \
		-target='$(TFM)module.gpu_inference[0].aws_ecr_repository.weights_sync' \
		-target='$(TFM)module.gpu_inference[0].aws_s3_bucket.weights' \
		-target='$(TFM)module.gpu_inference[0].aws_s3_bucket_public_access_block.weights' \
		-target='$(TFM)module.gpu_inference[0].aws_s3_bucket_server_side_encryption_configuration.weights' \
		-target='$(TFM)module.gpu_inference[0].aws_s3_bucket_policy.weights'

gpu-images: ## Mirror vllm/vllm-openai:VLLM_TAG into ECR (~11 GB) and push the weights-sync image
	$(eval VLLM_REPO := $(shell $(OUT) gpu_vllm_ecr_repository_url))
	$(eval SYNC_REPO := $(shell $(OUT) gpu_weights_sync_ecr_repository_url))
	aws ecr get-login-password --region $(REGION) | docker login --username AWS --password-stdin $(firstword $(subst /, ,$(VLLM_REPO)))
	docker pull --platform linux/amd64 vllm/vllm-openai:$(VLLM_TAG)
	docker tag vllm/vllm-openai:$(VLLM_TAG) $(VLLM_REPO):$(VLLM_TAG)
	docker push $(VLLM_REPO):$(VLLM_TAG)
	docker buildx build --platform linux/amd64 -t $(SYNC_REPO):latest --push $(SYNC_DIR)

gpu-weights: ## Download HF_MODEL from Hugging Face and upload it to the weights bucket
	scripts/upload_model_weights.sh $(HF_MODEL) $$($(OUT) gpu_weights_s3_uri)

gpu-on: ## Start the GPU tier now, outside the schedule (until the next scheduled stop)
	aws autoscaling update-auto-scaling-group --auto-scaling-group-name $$($(OUT) gpu_autoscaling_group_name) \
		--min-size 0 --max-size 1
	aws application-autoscaling register-scalable-target --service-namespace ecs \
		--scalable-dimension ecs:service:DesiredCount --min-capacity 1 --max-capacity 1 \
		--resource-id service/$$($(OUT) gpu_cluster_name)/$$($(OUT) gpu_service_name)
	@echo "Ready in ~10-15 min (instance boot, image pull, weights, model load): make gpu-status"

gpu-off: ## Stop the GPU tier now (until the next scheduled start)
	aws application-autoscaling register-scalable-target --service-namespace ecs \
		--scalable-dimension ecs:service:DesiredCount --min-capacity 0 --max-capacity 0 \
		--resource-id service/$$($(OUT) gpu_cluster_name)/$$($(OUT) gpu_service_name)
	aws autoscaling update-auto-scaling-group --auto-scaling-group-name $$($(OUT) gpu_autoscaling_group_name) \
		--min-size 0 --max-size 0 --desired-capacity 0

gpu-status: ## Instances, tasks and the schedule of the GPU tier
	@echo "schedule: $$($(OUT) gpu_schedule)"
	@aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $$($(OUT) gpu_autoscaling_group_name) \
		--query 'AutoScalingGroups[0].{min:MinSize,max:MaxSize,desired:DesiredCapacity,instances:Instances[].[InstanceType,LifecycleState]}'
	@aws ecs describe-services --cluster $$($(OUT) gpu_cluster_name) --services $$($(OUT) gpu_service_name) \
		--query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount,lastEvent:events[0].message}'

gpu-logs: ## Tail vLLM and weights-sync logs
	aws logs tail $$($(OUT) gpu_log_group_name) --follow

verify-phase3: ## Phase 3 check: GPU tier, weights, schedule, private route + Bedrock vs vLLM benchmark (RUNS=n)
	ENV=$(ENV) scripts/verify_phase3.sh

##@ Phase 4: RAG and the agent

.PHONY: kb-upload agent-live-test agentcore-test agent-logs agentcore-logs ingestion-logs verify-phase4
kb-upload: ## Upload data/kb/ to the docs bucket (S3 events trigger ingestion); deletes removed files too
	aws s3 sync data/kb s3://$$($(OUT) kb_bucket)/kb/ --delete --exclude "*" --include "*.md" --include "*.txt" --include "*.html" --include "*.pdf"

agent-live-test: ## Run services/agent/phase4_test.py inside the Fargate agent task (ECS Exec)
	CLUSTER=$$($(OUT) agent_cluster_name); \
	TASK=$$(aws ecs list-tasks --cluster $$CLUSTER --service-name $$($(OUT) agent_service_name) --query 'taskArns[0]' --output text); \
	aws ecs execute-command --cluster $$CLUSTER --task $$TASK --container agent --interactive --command "python3 /app/phase4_test.py"

agentcore-test: ## Run phase4_test.py against AgentCore Runtime from this machine (needs boto3)
	python3 $(AGENT_DIR)/phase4_test.py --agentcore-arn $$($(OUT) agentcore_runtime_arn) --region $(REGION)

agent-logs: ## Tail the Fargate agent logs
	aws logs tail $$($(OUT) agent_log_group_name) --follow

agentcore-logs: ## Tail the AgentCore Runtime logs of the agent
	aws logs tail /aws/bedrock-agentcore/runtimes/$$($(OUT) agentcore_runtime_id)-DEFAULT --follow

ingestion-logs: ## Tail the ingestion Lambda logs (one JSON line per document)
	aws logs tail $$($(OUT) ingestion_log_group_name) --follow

verify-phase4: ## Phase 4 check: ingestion, tools, agent on Fargate and on AgentCore (+ approval flow on both)
	ENV=$(ENV) scripts/verify_phase4.sh

##@ Phase 5: security

.PHONY: cognito-user cognito-token redteam verify-phase5
cognito-user: ## Create a staff user: make cognito-user EMAIL=a@b.com GROUP=agents|approvers (Cognito e-mails a temporary password)
	@test -n "$(EMAIL)" || (echo "EMAIL=... is required" && exit 1)
	aws cognito-idp admin-create-user --user-pool-id $$($(OUT) cognito_user_pool_id) --username "$(EMAIL)" \
		--user-attributes Name=email,Value="$(EMAIL)" Name=email_verified,Value=true --desired-delivery-mediums EMAIL >/dev/null
	aws cognito-idp admin-add-user-to-group --user-pool-id $$($(OUT) cognito_user_pool_id) --username "$(EMAIL)" --group-name agents
	@if [ "$(GROUP)" = "approvers" ]; then aws cognito-idp admin-add-user-to-group --user-pool-id $$($(OUT) cognito_user_pool_id) \
		--username "$(EMAIL)" --group-name approvers; fi
	@echo "created $(EMAIL) (groups: agents$(if $(filter approvers,$(GROUP)), approvers)); sign in at $$($(OUT) cognito_login_url)"

cognito-token: ## Print an ID token: make cognito-token EMAIL=a@b.com PASSWORD='...' (admin auth flow, needs IAM)
	@aws cognito-idp admin-initiate-auth --user-pool-id $$($(OUT) cognito_user_pool_id) --client-id $$($(OUT) cognito_client_id) \
		--auth-flow ADMIN_USER_PASSWORD_AUTH --auth-parameters USERNAME="$(EMAIL)",PASSWORD='$(PASSWORD)' \
		--query AuthenticationResult.IdToken --output text

redteam: ## Run the red-team set (evals/redteam) against the deployed agent through API Gateway
	ENV=$(ENV) scripts/run_redteam.sh

verify-phase5: ## Phase 5 check: Cognito + API Gateway, tool roles, guardrail, KMS/CloudTrail/GuardDuty/WAF, red team
	ENV=$(ENV) scripts/verify_phase5.sh

##@ Phase 6: cost engineering

.PHONY: cost-benchmark cost-model cost-report cost-dashboard verify-phase6
BENCH_ARGS ?=
COST_ARGS  ?=
DAYS       ?= 30

cost-benchmark: ## Benchmark small / large Bedrock + vLLM in the gateway, then price 10k/100k/1M req/month (BENCH_ARGS="--reps 2")
	@mkdir -p reports; STAMP=$$(date +%Y%m%d-%H%M%S); LOG=reports/benchmark-$$STAMP.log; JSON=reports/benchmark-$$STAMP.json; \
	echo ">> running gateway/benchmark/run_benchmark.py in the gateway task (vLLM only counts if the GPU tier is on: make gpu-on)"; \
	CLUSTER=$$($(OUT) gateway_cluster_name); \
	TASK=$$(aws ecs list-tasks --cluster $$CLUSTER --service-name $$($(OUT) gateway_service_name) --query 'taskArns[0]' --output text); \
	aws ecs execute-command --cluster $$CLUSTER --task $$TASK --container litellm --interactive \
		--command "python3 /app/benchmark/run_benchmark.py $(BENCH_ARGS)" 2>&1 | tr -d '\r' | tee $$LOG; \
	sed -n '/^BENCHMARK_JSON_BEGIN$$/,/^BENCHMARK_JSON_END$$/p' $$LOG | sed '1d;$$d' > $$JSON; \
	test -s $$JSON || { echo "no benchmark JSON in $$LOG (is the Phase 6 gateway image deployed? make deploy-phase-6)"; exit 1; }; \
	python3 evals/benchmark/cost_model.py $$JSON

cost-model: ## Re-price a benchmark: make cost-model RESULTS=reports/benchmark-<ts>.json COST_ARGS="--active-hours 730 --spot"
	@test -n "$(RESULTS)" || { echo "RESULTS=reports/benchmark-<ts>.json is required"; exit 1; }
	python3 evals/benchmark/cost_model.py $(RESULTS) $(COST_ARGS)

cost-report: ## Cost per tenant and model from the gateway's llm_cost logs for the last DAYS (default 30)
	ENV=$(ENV) DAYS=$(DAYS) scripts/cost_report.sh

cost-dashboard: ## Print the per-tenant cost dashboard URL
	@echo "$$($(OUT) cost_dashboard_url)"

verify-phase6: ## Phase 6 check: prices per deployment, llm_cost lines per tenant in CloudWatch, metrics, dashboard
	ENV=$(ENV) scripts/verify_phase6.sh

##@ Phase 7: observability, evals, load test

.PHONY: evals loadtest ops-dashboard alarms verify-phase7
PROFILE  ?= load
LT_MODEL ?= fast

evals: ## Agent eval set (~50 questions) through API Gateway: ONLY=kb-01,ap-01 CATEGORY=tools JUDGE=1 (report in reports/)
	ENV=$(ENV) ONLY=$(ONLY) CATEGORY=$(CATEGORY) JUDGE=$(JUDGE) scripts/run_evals.sh

loadtest: ## k6 load test of the gateway inside the VPC: PROFILE=smoke|load|stress|spike LT_MODEL=fast (report in reports/)
	ENV=$(ENV) PROFILE=$(PROFILE) MODEL=$(LT_MODEL) scripts/run_loadtest.sh

ops-dashboard: ## Print the ops dashboard and X-Ray links
	@echo "ops dashboard: $$($(OUT) ops_dashboard_url)"
	@echo "X-Ray traces:  $$($(OUT) xray_traces_url)"

alarms: ## List the ops alarms and their state
	@aws cloudwatch describe-alarms --alarm-name-prefix llm-ops-$(ENV)- --query 'MetricAlarms[].[StateValue,AlarmName]' --output table

verify-phase7: ## Phase 7 check: collector sidecars, a traced request through API/agent/gateway/tool in X-Ray, alarms, runners
	ENV=$(ENV) scripts/verify_phase7.sh

##@ Phase 8: CI/CD setup (once per AWS account; docs/cicd.md)

.PHONY: ci-bootstrap migrate-state
# One-time per AWS account: state bucket, GitHub OIDC provider, plan/deploy roles (infra/bootstrap), then
# backend.hcl for each environment. Prints the GitHub repository variables the workflows need.
CI_ENVS ?= dev prod
ci-bootstrap: ## S3 state bucket + GitHub OIDC + CI roles (once per account): GITHUB_REPO=owner/name
	@test -n "$(GITHUB_REPO)" || { echo "usage: make ci-bootstrap GITHUB_REPO=owner/name [REGION=us-east-1] [CI_ENVS=\"dev prod\"]"; exit 2; }
	terraform -chdir=infra/bootstrap init -input=false
	terraform -chdir=infra/bootstrap apply -input=false -var github_repository=$(GITHUB_REPO) -var region=$(REGION) \
		-var 'environments=[$(foreach e,$(CI_ENVS),"$(e)",)]'
	@BUCKET=$$(terraform -chdir=infra/bootstrap output -raw state_bucket); for e in $(CI_ENVS); do \
		printf 'bucket       = "%s"\nkey          = "llm-platform/%s/terraform.tfstate"\nregion       = "%s"\nencrypt      = true\nuse_lockfile = true\n' \
			"$$BUCKET" "$$e" "$(REGION)" > infra/envs/$$e/backend.hcl; echo ">> wrote infra/envs/$$e/backend.hcl"; done
	@echo; echo ">> GitHub: Settings -> Secrets and variables -> Actions -> Variables:"
	@terraform -chdir=infra/bootstrap output -json github_variables | python3 -c "import json,sys; [print(f'   {k} = {v}') for k,v in sorted(json.load(sys.stdin).items())]"
	@echo ">> Next: make migrate-state ENV=dev (if this machine has a local state), and create the GitHub environments dev and prod (prod: required reviewer)"

migrate-state: ## move this machine's local terraform.tfstate of ENV into the S3 bucket (once)
	@test -f $(TF_DIR)/backend.hcl || { echo "no $(TF_DIR)/backend.hcl: run make ci-bootstrap first"; exit 2; }
	terraform -chdir=$(TF_DIR) init -migrate-state -backend-config=backend.hcl
	@echo ">> state of $(ENV) is in S3 now; the local terraform.tfstate(.backup) can be deleted once 'make plan' works"

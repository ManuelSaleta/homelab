# ==============================================================================
# MOTHERSHIP HOMELAB GLOBAL VARIABLE DEFINITIONS
# ==============================================================================

# Kubernetes Directory Paths
INFRA_DIR := kubernetes/infrastructure
APPS_DIR  := kubernetes/applications

# Terraform & Packer Directory Paths
TERRAFORM_DIR := terraform/vm_provisioning
PACKER_DIR    := terraform/vm_provisioning/packer-k3s

# Packer Automation Variables
PACKER_FILE := ubuntu-vm-k3s.pkr.hcl
PACKER_VARS := packer.pkrvars.hcl

# Terraform Specific Resource Targets
WORKER_TARGET  := proxmox_virtual_environment_vm.k3s_worker
CONTROL_TARGET := proxmox_virtual_environment_vm.k3s_control

# ==============================================================================
# HOMELAB DOMAIN & TEST SUB-ZONE VARIABLES
# ==============================================================================
# Root domain for ingress and cluster services.
# Dynamically extracted from terraform.tfvars (checks domain_name, then homelab_domain)
# or overridden via shell: make apps-up DOMAIN_NAME=mydomain.com
DOMAIN_NAME ?= $(shell grep -E '^\s*(domain_name|homelab_domain)\s*=' $(TERRAFORM_DIR)/terraform.tfvars 2>/dev/null | head -n 1 | cut -d'=' -f2 | tr -d ' "' || echo "example.com")
ifeq ($(strip $(DOMAIN_NAME)),)
DOMAIN_NAME := example.com
endif
HOMELAB_DOMAIN ?= $(DOMAIN_NAME)

# Isolated test sub-zone domain (ADR 001 / Issue #35 & #36, defaults to test.<DOMAIN_NAME>)
TEST_DOMAIN_NAME ?= $(shell grep -E '^\s*test_domain_name\s*=' $(TERRAFORM_DIR)/terraform.tfvars 2>/dev/null | head -n 1 | cut -d'=' -f2 | tr -d ' "' || echo "")
ifeq ($(strip $(TEST_DOMAIN_NAME)),)
TEST_DOMAIN_NAME := test.$(DOMAIN_NAME)
endif

STAGE_SCRIPT := kubernetes/scripts/stage-pipeline.sh
MAINT_DIR    := scripts/maintenance
APP   ?= all
STAGE ?= all

# Manifest substitution helper macros (substitutes ${DOMAIN_NAME}, ${HOMELAB_DOMAIN}, and ${TEST_DOMAIN_NAME} safely anywhere in YAML)
APPLY_YAML  = DOMAIN_NAME=$(DOMAIN_NAME) HOMELAB_DOMAIN=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) envsubst '$${DOMAIN_NAME} $${HOMELAB_DOMAIN} $${TEST_DOMAIN_NAME}' < $(1) | kubectl apply -f -
DELETE_YAML = DOMAIN_NAME=$(DOMAIN_NAME) HOMELAB_DOMAIN=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) envsubst '$${DOMAIN_NAME} $${HOMELAB_DOMAIN} $${TEST_DOMAIN_NAME}' < $(1) | kubectl delete --ignore-not-found -f -

# Default goal when running 'make' without targets
.DEFAULT_GOAL := help

# ==============================================================================
# GLOBAL PHONY DECLARATIONS
# ==============================================================================
.PHONY: help init-all clean-all
.PHONY: p-init p-validate p-build p-debug p-clean
.PHONY: t-init t-validate t-clean t-plan-infra t-apply-infra t-plan-k3s t-apply-k3s
.PHONY: infra-up infra-down infra-status disable-servicelb
.PHONY: apps-up apps-down apps-status karakeep-up karakeep-down vaultwarden-up vaultwarden-down pihole-up pihole-down homepage-up homepage-down grafana-up grafana-down navidrome-up navidrome-down media-shared-up plex-up plex-down jellyfin-up jellyfin-down uptime-kuma-up uptime-kuma-down media-sync-up media-sync-down jarvis-up jarvis-down
.PHONY: wait-for-cluster deploy-all redeploy-workers redeploy-all destroy-workers destroy-manager destroy-all drain-worker-02
.PHONY: install-loki install-alloy install-promstack grafana-pass promstack-install-all promstack-clean
.PHONY: test-render test-validate test-up test-verify test-down promote rollback-prod
.PHONY: secrets-check secrets-scan gitleaks-install husky-install
.PHONY: maintenance-preflight maintenance-backup maintenance-upgrade maintenance-postcheck maintenance-all

# ==============================================================================
# 📋 HELP MENU SYSTEM
# ==============================================================================
help: ## Show this interactive help menu with descriptions
	@echo "========================================================================"
	@echo "               MOTHERSHIP HOMELAB MASTER AUTO-TUNER                     "
	@echo "========================================================================"
	@echo "Global Operations:"
	@echo "  make init-all         - Initialize both Packer and Terraform toolchains"
	@echo "  make clean-all        - Wipe local build caches and temporary footprints"
	@echo ""
	@echo "Packer (Golden Image Baking):"
	@echo "  make p-init           - Initialize Packer plugins"
	@echo "  make p-validate       - Validate Packer syntax and environment configs"
	@echo "  make p-build          - Bake fresh production VM template on Proxmox"
	@echo "  make p-debug          - Run interactive debug image build"
	@echo "  make p-clean          - Purge temporary Packer caches"
	@echo ""
	@echo "Terraform (Compute Provisioning):"
	@echo "  make t-init           - Initialize OpenTofu/Terraform modules"
	@echo "  make t-validate       - Code format and check syntax architecture"
	@echo "  make t-plan-infra     - Preview compute infrastructure changes only"
	@echo "  make t-apply-infra    - Provision Proxmox VMs (Control, Workers, NAS)"
	@echo "  make t-plan-k3s       - Preview cluster secret/config-map injection"
	@echo "  make t-apply-k3s      - Ship orchestration environment configurations"
	@echo ""
	@echo "Kubernetes Core Infrastructure:"
	@echo "  make infra-up         - Deploy MetalLB, Tailscale, Cloudflare tunnels"
	@echo "  make infra-down       - Remove core network infrastructure workloads"
	@echo "  make infra-status     - Check networking stack resource health"
	@echo "  make disable-servicelb - Disable Klipper ServiceLB and taint control plane"
	@echo ""
	@echo "Kubernetes Shared Applications:"
	@echo "  make apps-up               - Ship entire user-facing cluster software stack"
	@echo "  make apps-down             - Complete cluster software stacks wipe"
	@echo "  make apps-status           - Check status of running application pods"
	@echo "  make karakeep-up/down      - Target deployment specifically for Karakeep"
	@echo "  make vaultwarden-up/down   - Target deployment specifically for Vaultwarden"
	@echo "  make pihole-up/down        - Target deployment specifically for Pi-hole"
	@echo "  make homepage-up/down      - Target deployment specifically for Homepage"
	@echo "  make uptime-kuma-up/down   - Target deployment specifically for Uptime Kuma"
	@echo "  make navidrome-up/down     - Target deployment specifically for Navidrome Music Server"
	@echo "  make plex-up/down          - Target deployment specifically for Plex Media Server"
	@echo "  make jellyfin-up/down      - Target deployment specifically for Jellyfin Media Server"
	@echo "  make media-sync-up/down    - Target deployment specifically for Media Acquisition Pipeline"
	@echo "  make jarvis-up/down        - Target deployment specifically for Jarvis.Sharp SlackOps Daemon"
	@echo ""
	@echo "Staged Deployment & Promotion Pipeline (Test -> Production):"
	@echo "  make test-validate [APP=x] - Validate static YAML & test sub-zone isolation rules"
	@echo "  make test-up [APP=x]       - Deploy workload(s) to isolated *.test.$(DOMAIN_NAME) environment"
	@echo "  make test-verify [APP=x]   - Verify test pod rollouts and HTTPS Ingress health gates"
	@echo "  make test-down [APP=x]     - Tear down staged test workload(s)"
	@echo "  make promote [APP=x]       - Stage in test -> verify -> promote to prod (auto-rollback on fail)"
	@echo "  make rollback-prod [APP=x] - Roll back production deployment(s) to previous revision"
	@echo ""
	@echo "Cluster Lifecycle Control Matrix:"
	@echo "  make deploy-all            - Orchestrate full stack: compute provisioning up to configs"
	@echo "  make redeploy-workers      - Tear down environments, validate, and rebuild"
	@echo "  make redeploy-all          - Ultimate sequence: Nuke, Re-bake Image, Spin up cluster"
	@echo "  make destroy-workers       - Target and dismantle worker pools immediately"
	@echo "  make destroy-manager       - Target and dismantle control-plane node immediately"
	@echo "  make destroy-all           - Safely prompt and nuke entire cluster ecosystem"
	@echo ""
	@echo "Cluster Monitoring & Observability Stack:"
	@echo "  make promstack-install-all - Staggered full deploy: Operator -> Loki -> Alloy"
	@echo "  make install-promstack     - Spin up Kube-Prometheus-Stack core infrastructure"
	@echo "  make install-loki          - Deploy Grafana Loki log aggregation engine"
	@echo "  make install-alloy         - Deploy Grafana Alloy telemetry collection agent"
	@echo "  make grafana-up/down       - Target deployment specifically for Grafana layer"
	@echo "  make promstack-clean       - Complete teardown of Loki, Alloy, and Prom-Stack"
	@echo "  make grafana-pass          - Fetch and decode the active Grafana admin password"
	@echo ""
	@echo "Host & Cluster Maintenance Pipeline (Proxmox + Ubuntu 26.04.1 Rebuild):"
	@echo "  make maintenance-preflight              - Read-only pre-flight audit & baseline capture"
	@echo "  make maintenance-backup                 - Export non-NFS state, vzdump snapshots & cleanup"
	@echo "  make maintenance-upgrade [STAGE=x]      - Upgrade Proxmox host & rebuild K3s VMs (host|vms|all)"
	@echo "  make maintenance-postcheck              - Post-upgrade cleanup, health gates & sitrep report"
	@echo "  make maintenance-all                    - Run full gated maintenance pipeline end-to-end"
	@echo "========================================================================"
	@echo ""
	@echo "Parsed Inline Macro Tasks:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

# ==============================================================================
# ⚡ SUPER PIPELINES (CROSS-DOMAIN PIPELINES)
# ==============================================================================

init-all: p-init t-init ## Total Workspace Initialization: Initialize both Packer and Terraform plugins
	@echo "✨ Whole workspace toolchains fully initialized."

clean-all: p-clean t-clean ## Total Workspace Purge: Wipe local Packer caches and temporary Terraform files
	@echo "🧹 All local build and cache matrices have been swept completely clean."

deploy-all: t-apply-infra wait-for-cluster t-apply-k3s ## Full Stack Deploy: Build VMs, wait for health check, push configs
	@echo "🚀 Full environment provisioned and ready for operations!"

redeploy-workers: ## Teardown infrastructure, validate syntax, and deploy fresh via phased pipeline
	@echo "🚨 Kicking off a full infrastructure regeneration cycle..."
	-$(MAKE) destroy-all
	$(MAKE) t-validate
	$(MAKE) deploy-all
	@echo "🎯 Fresh deployment layer successfully executed."

redeploy-all: ## Complete Lifecycle Reset: Nuke environment, re-bake Packer template, and spin up cluster
	@echo "🚀 Initiating full stack reset (Teardown -> Re-bake Image -> Deploy)..."
	-$(MAKE) destroy-all
	$(MAKE) p-build
	$(MAKE) t-init
	$(MAKE) deploy-all
	@echo "✨ Whole setup regenerated from bare-metal template up to cluster."

# ==============================================================================
# 🛠️ PACKER TARGETS (GOLDEN IMAGE BAKING)
# ==============================================================================

p-init: ## Initialize Packer plugins and dependencies
	@echo "=> Initializing Packer toolchain..."
	cd $(PACKER_DIR) && packer init $(PACKER_FILE)

p-validate: p-init ## Check the Packer syntax and configuration variables
	@echo "=> Validating Packer configuration..."
	cd $(PACKER_DIR) && packer validate -var-file="$(PACKER_VARS)" $(PACKER_FILE)

p-build: p-validate ## Standard automated VM template build on Proxmox
	@echo "=> Starting production Packer build..."
	cd $(PACKER_DIR) && PKR_VAR_vm_password_hash="$$(openssl passwd -6 "$$(openssl rand -hex 32)")" packer build -var-file="$(PACKER_VARS)" $(PACKER_FILE)

p-debug: p-validate ## Interactive debug build (pauses on steps, keeps SSH open)
	@echo "=> Starting debug Packer build..."
	cd $(PACKER_DIR) && PACKER_LOG=1 packer build -debug -var-file="$(PACKER_VARS)" $(PACKER_FILE)

p-clean: ## Remove packer cache artifacts
	@echo "=> Cleaning packer cache..."
	rm -rf $(PACKER_DIR)/packer_cache/

# ==============================================================================
# 📦 TERRAFORM TARGETS (COMPUTE PROVISIONING)
# ==============================================================================

t-init: ## Initialize the terraform working directory and download providers
	@echo "=> Initializing OpenTofu/Terraform modules and providers..."
	terraform  -chdir=$(TERRAFORM_DIR) init

t-validate: ## Validate the underlying syntax formatting syntax architecture
	@echo "=> Formatting and validating configuration code..."
	terraform -chdir=$(TERRAFORM_DIR) fmt
	terraform -chdir=$(TERRAFORM_DIR) validate

# ==============================================================================
# Adding your configs here, applies to both plan and apply
# ==============================================================================
INFRA_TARGETS := proxmox_virtual_environment_vm.k3s_control \
                 proxmox_virtual_environment_vm.k3s_worker \
                 proxmox_virtual_environment_container.micro_nas

K3S_TARGETS   := kubernetes_secret_v1.vaultwarden_secret \
                 kubernetes_secret_v1.cloudflare_tunnel_secret \
                 kubernetes_secret_v1.traefik_cloudflare_api_token \
                 kubernetes_secret_v1.pihole_secret \
                 kubernetes_secret_v1.proxmox_secret \
                 kubernetes_secret_v1.grafana-secret \
                 kubernetes_secret_v1.homepage_media_secret \
                 kubernetes_secret_v1.promstack_grafana_secret \
                 kubernetes_secret_v1.karakeep_secret \
                 kubernetes_secret_v1.plex_secret \
                 kubernetes_secret_v1.media_sync_secrets \
                 kubernetes_secret_v1.media_sync_ssh_secret \
                 kubernetes_secret_v1.jarvis_secrets \
                 kubernetes_secret_v1.tailscale_secret \
                 kubernetes_secret_v1.homepage_background \
                 kubernetes_config_map_v1.homepage_config

# ==============================================================================
# Helper Flags Construction
# ==============================================================================
INFRA_FLAGS := $(addprefix -target=,$(INFRA_TARGETS))
K3S_FLAGS   := $(addprefix -target=,$(K3S_TARGETS))

# Base Terraform execution command
TF := terraform -chdir=$(TERRAFORM_DIR)

# ==============================================================================
# Infrastructure Targets
# ==============================================================================
t-plan-infra: ## Plan the compute/infrastructure resources only
	@echo "=> Planning infrastructure only..."
	$(TF) plan $(INFRA_FLAGS)

t-apply-infra: ## Apply infrastructure changes with auto-approval
	@echo "=> Applying infrastructure only..."
	$(TF) apply -auto-approve $(INFRA_FLAGS)

# ==============================================================================
# K3s / Kubernetes Layer Targets
# ==============================================================================
t-plan-k3s: ## Plan the Kubernetes control layer resources only
	@echo "=> Planning Kubernetes configuration layer..."
	$(TF) plan $(K3S_FLAGS)

t-apply-k3s: ## Apply Kubernetes configurations with auto-approval
	@echo "=> Applying Kubernetes configuration layer..."
	$(TF) apply -auto-approve $(K3S_FLAGS)

wait-for-cluster: ## Block execution until the K3s cluster API endpoints respond green (max 60s)
	@echo "=> Waiting for K3s API (https://192.168.1.185:6443/readyz) to come online..."
	@for i in $$(seq 1 30); do \
		if curl -k -s --max-time 3 https://192.168.1.185:6443/readyz > /dev/null && kubectl get --raw='/readyz' > /dev/null 2>&1; then \
			echo "=> Cluster is ready for configuration!"; \
			exit 0; \
		fi; \
		if [ $$i -eq 30 ]; then \
			echo "❌ Timed out after 60s waiting for https://192.168.1.185:6443/readyz"; \
			exit 1; \
		fi; \
		sleep 2; \
	done

t-clean: ## Clear out transient terraform cache footprints and local log locks
	@echo "=> Clearing local terraform execution cache..."
	rm -rf $(TERRAFORM_DIR)/.terraform/providers/
	rm -f $(TERRAFORM_DIR)/.terraform.lock.hcl

# ==============================================================================
# ☢️ LIFECYCLE DESTRUCTION CONTROLS
# ==============================================================================

drain-worker-02: ## Safely cordon and drain k3s-worker-02 before scaling down to dual-node
	@echo "⚠️ Cordoning and draining k3s-worker-02..."
	-kubectl cordon k3s-worker-02
	-kubectl drain k3s-worker-02 --delete-emptydir-data --ignore-daemonsets --force
	@echo "✅ k3s-worker-02 drained safely. Ready for 'make t-apply-infra'."

destroy-workers: ## Target and destroy only the worker nodes pool instantly
	@echo "⚠️  Targeting worker node destruction..."
	terraform  -chdir=$(TERRAFORM_DIR) destroy -target="$(WORKER_TARGET)" --auto-approve

destroy-manager: ## Target and destroy only the control plane manager node instantly
	@echo "⚠️  Targeting control plane manager node destruction..."
	terraform  -chdir=$(TERRAFORM_DIR) destroy -target="$(CONTROL_TARGET)" --auto-approve

destroy-all: ## Completely tear down the entire cluster infrastructure layout (With Safety Prompt)
	@echo -n "☢️:.WARNING!.:☢️: You are about to completely nuke the entire cluster layout. Proceed? [y/N]: " && \
	read ans && [ $${ans:-N} = y ] || [ $${ans:-N} = Y ] || [ $${ans:-N} = yes ] || [ $${ans:-N} = YES ] || \
	(echo "❌ Destruction aborted." && exit 1)
	terraform  -chdir=$(TERRAFORM_DIR) destroy --auto-approve

# ==============================================================================
# 🌐 KUBERNETES INFRASTRUCTURE CORE
# ==============================================================================

infra-up: ## Deploy Cluster Infrastructure Core Layers
	@echo "🚀 Deploying Cluster Infrastructure Core Layers (Domain: $(HOMELAB_DOMAIN), Test: $(TEST_DOMAIN_NAME))..."
	$(call APPLY_YAML,$(INFRA_DIR)/metallb-config.yaml)
	$(call APPLY_YAML,$(INFRA_DIR)/traefik-dns-config.yaml)
	$(call APPLY_YAML,$(INFRA_DIR)/cloudflared-config.yaml)
	$(call APPLY_YAML,$(INFRA_DIR)/test-namespaces.yaml)

infra-down: ## Tear down Core Infrastructure Layers
	@echo "⚠️ Tearing down Core Infrastructure Layers..."
	$(call DELETE_YAML,$(INFRA_DIR)/metallb-config.yaml)
	$(call DELETE_YAML,$(INFRA_DIR)/traefik-dns-config.yaml)
	$(call DELETE_YAML,$(INFRA_DIR)/cloudflared-config.yaml)

infra-status:
	@echo "🔍 Checking Infrastructure Workloads..."
	kubectl get pods,svc,endpointslices -n networking

disable-servicelb: ## Disable K3s Klipper ServiceLB and taint control-plane node (requires passwordless sudo)
	@echo "=> Disabling K3s Klipper ServiceLB and tainting control-plane node..."
	@ssh -o StrictHostKeyChecking=accept-new gman@192.168.1.185 "sudo mkdir -p /etc/rancher/k3s && EXISTING_TOKEN=\$$(sudo grep -E '^token:' /etc/rancher/k3s/config.yaml 2>/dev/null || true) && sudo install -m 0600 -o root -g root /dev/null /etc/rancher/k3s/config.yaml && { [ -n \"\$$EXISTING_TOKEN\" ] && printf '%s\n' \"\$$EXISTING_TOKEN\"; printf 'disable:\n  - servicelb\nnode-taint:\n  - \"node-role.kubernetes.io/control-plane=true:NoSchedule\"\n'; } | sudo tee /etc/rancher/k3s/config.yaml > /dev/null && sudo chmod 0600 /etc/rancher/k3s/config.yaml && sudo systemctl restart k3s"
	@$(MAKE) wait-for-cluster
	@kubectl taint nodes k3s-control-01 node-role.kubernetes.io/control-plane=true:NoSchedule --overwrite
	@kubectl label nodes -l '!node-role.kubernetes.io/control-plane' node-role.kubernetes.io/worker=worker --overwrite
	@echo "✅ K3s restarted with ServiceLB disabled and control-plane taint applied. MetalLB now manages LoadBalancers."


# ==============================================================================
# 🚀 KUBERNETES INDIVIDUAL & GLOBAL APPLICATION GROUPS
# ==============================================================================

karakeep-up:
	@echo "🎯 Deploying Karakeep Application (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/karakeep/karakeep-deployment.yaml)
	kubectl apply -f $(APPS_DIR)/karakeep/karakeep-meili.yaml
	kubectl apply -f $(APPS_DIR)/karakeep/karakeep-browser.yaml

karakeep-down:
	@echo "💥 Removing Karakeep Application..."
	$(call DELETE_YAML,$(APPS_DIR)/karakeep/karakeep-deployment.yaml)
	kubectl delete -f $(APPS_DIR)/karakeep/karakeep-meili.yaml --ignore-not-found
	kubectl delete -f $(APPS_DIR)/karakeep/karakeep-browser.yaml --ignore-not-found

vaultwarden-up:
	@echo "🎯 Deploying Vaultwarden (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/vaultwarden/vaultwarden-deployment.yaml)

vaultwarden-down:
	@echo "💥 Removing Vaultwarden Deployment..."
	$(call DELETE_YAML,$(APPS_DIR)/vaultwarden/vaultwarden-deployment.yaml)

pihole-up:
	@echo "🎯 Deploying Pi-hole DNS Engine (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/pihole/pihole-deployment.yaml)

pihole-down:
	@echo "💥 Removing Pi-hole Deployment..."
	$(call DELETE_YAML,$(APPS_DIR)/pihole/pihole-deployment.yaml)

homepage-up:
	@echo "🏠 Deploying Homepage Dashboard (Domain: $(HOMELAB_DOMAIN))..."
	kubectl apply -f $(APPS_DIR)/homepage/rbac.yaml
	$(call APPLY_YAML,$(APPS_DIR)/homepage/homepage-deployment.yaml)

homepage-down:
	@echo "💥 Removing Homepage Dashboard..."
	$(call DELETE_YAML,$(APPS_DIR)/homepage/homepage-deployment.yaml)
	kubectl delete -f $(APPS_DIR)/homepage/rbac.yaml --ignore-not-found

uptime-kuma-up:
	@echo "🎯 Deploying Uptime Kuma (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/uptime-kuma/uptime-kuma-deployment.yaml)

uptime-kuma-down:
	@echo "💥 Removing Uptime Kuma Deployment..."
	$(call DELETE_YAML,$(APPS_DIR)/uptime-kuma/uptime-kuma-deployment.yaml)

grafana-up:
	@echo "📊 Deploying Grafana & Logging Stack (Domain: $(HOMELAB_DOMAIN))..."
	kubectl apply -f $(APPS_DIR)/monitoring/grafana-loki-alerts.yaml
	kubectl apply -f $(APPS_DIR)/monitoring/grafana-alerting-contact-points.yaml
	$(call APPLY_YAML,$(APPS_DIR)/monitoring/prometheus-stack.yaml)
	kubectl apply -f $(APPS_DIR)/monitoring/loki.yaml
	kubectl apply -f $(APPS_DIR)/monitoring/alloy.yaml
	kubectl apply -f $(APPS_DIR)/monitoring/log-dashboards.yaml
	kubectl apply -f $(APPS_DIR)/monitoring/media-acquisition-dashboard.yaml

grafana-down:
	@echo "💥 Removing Grafana & Logging Stack..."
	kubectl delete -f $(APPS_DIR)/monitoring/grafana-alerting-contact-points.yaml --ignore-not-found
	kubectl delete -f $(APPS_DIR)/monitoring/grafana-loki-alerts.yaml --ignore-not-found
	kubectl delete -f $(APPS_DIR)/monitoring/media-acquisition-dashboard.yaml --ignore-not-found
	kubectl delete -f $(APPS_DIR)/monitoring/log-dashboards.yaml --ignore-not-found
	kubectl delete -f $(APPS_DIR)/monitoring/alloy.yaml --ignore-not-found
	kubectl delete -f $(APPS_DIR)/monitoring/loki.yaml --ignore-not-found
	$(call DELETE_YAML,$(APPS_DIR)/monitoring/prometheus-stack.yaml)

navidrome-up:
	@echo "🎵 Deploying Navidrome Music Server (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/navidrome/navidrome-deployment.yaml)

navidrome-down:
	@echo "💥 Removing Navidrome Deployment..."
	$(call DELETE_YAML,$(APPS_DIR)/navidrome/navidrome-deployment.yaml)

media-shared-up:
	@echo "💾 Deploying Shared Media Library PV/PVC..."
	$(call APPLY_YAML,$(APPS_DIR)/media-shared/media-library-pvc.yaml)

plex-up: media-shared-up
	@echo "🎬 Deploying Plex Media Server (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/plex/plex-deployment.yaml)

plex-down:
	@echo "💥 Removing Plex Media Server Deployment..."
	$(call DELETE_YAML,$(APPS_DIR)/plex/plex-deployment.yaml)

jellyfin-up: media-shared-up
	@echo "🍿 Deploying Jellyfin Media Server (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/jellyfin/jellyfin-deployment.yaml)

jellyfin-down:
	@echo "💥 Removing Jellyfin Media Server Deployment..."
	$(call DELETE_YAML,$(APPS_DIR)/jellyfin/jellyfin-deployment.yaml)

media-sync-up: media-shared-up
	@echo "⚡ Deploying Media Acquisition & VPN Sync Pipeline (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/media-sync/media-sync-deployment.yaml)

media-sync-down:
	@echo "💥 Removing Media Acquisition & VPN Sync Pipeline..."
	$(call DELETE_YAML,$(APPS_DIR)/media-sync/media-sync-deployment.yaml)

jarvis-up:
	@echo "🤖 Deploying Jarvis.Sharp SlackOps Daemon (Domain: $(HOMELAB_DOMAIN))..."
	$(call APPLY_YAML,$(APPS_DIR)/jarvis-sharp/jarvis-deployment.yaml)

jarvis-down:
	@echo "💥 Removing Jarvis.Sharp SlackOps Daemon..."
	$(call DELETE_YAML,$(APPS_DIR)/jarvis-sharp/jarvis-deployment.yaml)

apps-up: pihole-up homepage-up vaultwarden-up karakeep-up uptime-kuma-up navidrome-up media-shared-up plex-up jellyfin-up media-sync-up jarvis-up ## Deploy all applications at once
	@echo "✅ All applications applied successfully with domain: $(HOMELAB_DOMAIN)."

apps-down: ## Tear down all cluster workloads with a safety step
	@echo "🛑 WARNING: You are about to wipe all apps. Press Ctrl+C to abort, or Enter to continue..."
	@read _
	$(MAKE) pihole-down homepage-down vaultwarden-down karakeep-down uptime-kuma-down navidrome-down plex-down jellyfin-down media-sync-down jarvis-down

apps-status:
	@echo "🔍 Checking Application Status..."
	kubectl get pods,deployments,ingress -n networking
	kubectl get pods,deployments,ingress -n media
	kubectl get pods,deployments,svc -n monitoring -l app=jarvis-sharp



# ==============================================================================
#  📊 MONITORING
# ==============================================================================

NAMESPACE=monitoring

# The 'all' recipe now staggers the deployment
promstack-install-all: install-promstack
	@echo "--- Waiting for Prometheus stack to be ready ---"
	@kubectl rollout status deployment/promstack-kube-prometheus-operator -n $(NAMESPACE) --timeout=300s
	@$(MAKE) install-loki
	@echo "--- Waiting for Loki to be ready ---"
	@kubectl rollout status statefulset/my-loki -n $(NAMESPACE) --timeout=300s
	@$(MAKE) install-alloy

install-loki: ## Install Loki via Helm with correct path values
	helm upgrade --install my-loki grafana/loki -n $(NAMESPACE) --create-namespace -f $(APPS_DIR)/monitoring/loki-values.yaml

install-alloy: ## Install Grafana Alloy via Helm with correct path values
	helm upgrade --install my-alloy grafana/alloy -n $(NAMESPACE) -f $(APPS_DIR)/monitoring/alloy-values.yaml

install-promstack: ## Install Kube-Prometheus-Stack via Helm with correct path values
	helm upgrade --install promstack prometheus-community/kube-prometheus-stack -n $(NAMESPACE) --create-namespace \
		-f $(APPS_DIR)/monitoring/prometheus-values.yaml \
		--set-string grafana."grafana\.ini".server.root_url="https://grafana.$(HOMELAB_DOMAIN)/" \
		--set-string grafana.ingress.hosts[0]="grafana.$(HOMELAB_DOMAIN)"

promstack-clean:
	helm uninstall my-loki my-alloy promstack -n $(NAMESPACE)

grafana-pass:
	@echo "Grafana Admin Password: $(shell kubectl get secret --namespace $(NAMESPACE) promstack-grafana -o jsonpath="{.data.admin-password}" | base64 --decode ; echo)"

# ==============================================================================
# 🔒 SECURITY & SECRETS AUTOMATION (Gitleaks + Husky)
# ==============================================================================

GITLEAKS_VERSION ?= 8.30.1

secrets-check: ## Scan staged git changes for plaintext secrets with Gitleaks
	@echo "🔍 Scanning staged changes with Gitleaks..."
	@gitleaks protect --staged --verbose

secrets-scan: ## Scan entire repository git history for secrets with Gitleaks
	@echo "🔍 Scanning full git history with Gitleaks..."
	@gitleaks detect --verbose

gitleaks-install: ## Download and install Gitleaks standalone binary into ~/.local/bin
	@echo "📦 Installing Gitleaks v$(GITLEAKS_VERSION) into $(HOME)/.local/bin..."
	@mkdir -p $(HOME)/.local/bin
	@curl -sSL https://github.com/gitleaks/gitleaks/releases/download/v$(GITLEAKS_VERSION)/gitleaks_$(GITLEAKS_VERSION)_linux_x64.tar.gz | tar -xz -C $(HOME)/.local/bin gitleaks
	@chmod +x $(HOME)/.local/bin/gitleaks
	@echo "✅ Gitleaks installed successfully: $$($(HOME)/.local/bin/gitleaks version)"

husky-install: ## Install npm dependencies and initialize Husky git hooks
	@echo "📦 Initializing Husky git hooks..."
	@npm install
	@npx husky
	@echo "✅ Husky pre-commit hooks configured."

# ==============================================================================
# 🚦 STAGED DEPLOYMENT & PROMOTION PIPELINE (ADR 001 / Issue #35 & #36)
# ==============================================================================

test-render: ## Render isolated test manifest(s) for APP (default: all) to stdout
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) render-test $(APP)

test-validate: ## Validate YAML syntax, domain substitution, and test isolation invariants
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) validate-static $(APP)

test-up: ## Deploy workload(s) to isolated test-* namespaces and *.$(TEST_DOMAIN_NAME)
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) test-up $(APP)

test-verify: ## Run pod readiness and HTTPS Ingress health verification against test environment
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) test-verify $(APP)

test-down: ## Tear down staged test workload(s) in test-* namespaces
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) test-down $(APP)

promote: ## Stage in test -> verify health gates -> promote to production (auto-rollback on failure)
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) promote $(APP)

rollback-prod: ## Roll back production deployment(s) for APP to previous revision
	@DOMAIN_NAME=$(DOMAIN_NAME) TEST_DOMAIN_NAME=$(TEST_DOMAIN_NAME) $(STAGE_SCRIPT) rollback-prod $(APP)

# ==============================================================================
# 🛠️ HOST & CLUSTER MAINTENANCE PIPELINE (Issue #84)
# ==============================================================================

maintenance-preflight: ## Read-only pre-flight validation of IaC, SSH, Proxmox, ISO, NFS & K3s health
	@DOMAIN_NAME=$(DOMAIN_NAME) $(MAINT_DIR)/preflight_check.sh

maintenance-backup: ## Back up IaC, /etc/pve, non-NFS K3s volumes, vzdump snapshots & pre-clean
	@DOMAIN_NAME=$(DOMAIN_NAME) $(MAINT_DIR)/backup_cleanup.sh

maintenance-upgrade: ## Upgrade Proxmox host OS and/or rebuild K3s VMs onto Ubuntu 26.04.1 (STAGE=host|vms|all)
	@DOMAIN_NAME=$(DOMAIN_NAME) STAGE=$(STAGE) $(MAINT_DIR)/system_upgrade.sh $(STAGE)

maintenance-postcheck: ## Run post-upgrade cleanup, before/after version checks & health gates
	@DOMAIN_NAME=$(DOMAIN_NAME) $(MAINT_DIR)/post_check.sh

maintenance-all: maintenance-preflight maintenance-backup maintenance-upgrade maintenance-postcheck ## Execute full 4-stage gated maintenance pipeline
	@echo "✅ Full maintenance pipeline completed successfully."




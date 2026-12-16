#!/usr/bin/env bash
# ==============================================================================
# Mothership Homelab: Shared Maintenance Pipeline Library (Issue #84)
# ==============================================================================
# Provides shared configuration, logging, run-directory management, stage gate
# markers, dry-run wrappers, SSH helpers, and safety guardrails for:
#   1. scripts/maintenance/preflight_check.sh
#   2. scripts/maintenance/backup_cleanup.sh
#   3. scripts/maintenance/system_upgrade.sh
#   4. scripts/maintenance/post_check.sh
# ==============================================================================
set -euo pipefail

MAINT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${MAINT_DIR}/../.." && pwd)"
export ROOT_DIR
export TERRAFORM_DIR="${ROOT_DIR}/terraform/vm_provisioning"
export PACKER_DIR="${TERRAFORM_DIR}/packer-k3s"
export INFRA_DIR="${ROOT_DIR}/kubernetes/infrastructure"
export APPS_DIR="${ROOT_DIR}/kubernetes/applications"
export BACKUP_ROOT="${BACKUP_ROOT:-${ROOT_DIR}/backup/maintenance}"

# Resolve DOMAIN_NAME dynamically from terraform.tfvars (never hardcode root domains)
if [[ -z "${DOMAIN_NAME:-}" ]]; then
  DOMAIN_NAME="$(grep -E '^\s*(domain_name|homelab_domain)\s*=' "${TERRAFORM_DIR}/terraform.tfvars" 2>/dev/null | head -n 1 | cut -d'=' -f2 | tr -d ' "' || true)"
  DOMAIN_NAME="${DOMAIN_NAME:-example.com}"
fi
export DOMAIN_NAME
export HOMELAB_DOMAIN="${HOMELAB_DOMAIN:-${DOMAIN_NAME}}"

# Fleet host & resource topology defaults (overridable via environment variables)
PVE_IP="${PVE_IP:-192.168.1.200}"
NAS_IP="${NAS_IP:-192.168.1.250}"
CONTROL_IP="${CONTROL_IP:-192.168.1.185}"
WORKER_IP="${WORKER_IP:-192.168.1.210}"

PVE_HOST="${PVE_HOST:-root@${PVE_IP}}"
NAS_HOST="${NAS_HOST:-gman@${NAS_IP}}"
CONTROL_HOST="${CONTROL_HOST:-gman@${CONTROL_IP}}"
WORKER_HOST="${WORKER_HOST:-gman@${WORKER_IP}}"

TRAEFIK_VIP="${TRAEFIK_VIP:-192.168.1.240}"
PIHOLE_VIP="${PIHOLE_VIP:-192.168.1.242}"
VAULTWARDEN_VIP="${VAULTWARDEN_VIP:-192.168.1.243}"

VM_CONTROL_ID="${VM_CONTROL_ID:-100}"
VM_WORKER_ID="${VM_WORKER_ID:-210}"
CT_NAS_ID="${CT_NAS_ID:-250}"
TEMPLATE_VM_ID="${TEMPLATE_VM_ID:-777}"

TARGET_UBUNTU_ISO="${TARGET_UBUNTU_ISO:-ubuntu-26.04.1-live-server-amd64.iso}"
TARGET_UBUNTU_RELEASE="${TARGET_UBUNTU_RELEASE:-26.04}"
EXPECTED_ISO_SHA256="${EXPECTED_ISO_SHA256:-}"
METALLB_VERSION="${METALLB_VERSION:-v0.14.8}"
KEEP_RUNS="${KEEP_RUNS:-3}"
KEEP_VZDUMPS="${KEEP_VZDUMPS:-1}"

# Execution control flags
DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
FORCE_STAGE="${FORCE_STAGE:-0}"
BACKUP_LOKI="${BACKUP_LOKI:-0}"
SKIP_VZDUMP="${SKIP_VZDUMP:-0}"

SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout=10
  -o ServerAliveInterval=15
  -o ServerAliveCountMax=3
)

# ANSI color helpers (disabled automatically when stdout is not a TTY and NO_COLOR is set)
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_CYAN='\033[36m'
  C_GREEN='\033[32m'
  C_YELLOW='\033[33m'
  C_RED='\033[31m'
else
  C_RESET=''
  C_BOLD=''
  C_CYAN=''
  C_GREEN=''
  C_YELLOW=''
  C_RED=''
fi

RUN_DIR="${RUN_DIR:-}"
RUN_LOG=""

_append_run_log() {
  local level="$1"
  shift
  if [[ -n "${RUN_LOG}" && -d "$(dirname "${RUN_LOG}")" ]]; then
    printf '[%s] [%-5s] %s\n' "$(date -Iseconds)" "${level}" "$*" >> "${RUN_LOG}"
  fi
}

log_section() {
  printf '\n%b========================================================================%b\n' "${C_CYAN}" "${C_RESET}"
  printf '%b  %s%b\n' "${C_BOLD}${C_CYAN}" "$*" "${C_RESET}"
  printf '%b========================================================================%b\n' "${C_CYAN}" "${C_RESET}"
  _append_run_log "SECT" "$*"
}

log_info() {
  printf '%b[INFO]%b  %s\n' "${C_CYAN}" "${C_RESET}" "$*"
  _append_run_log "INFO" "$*"
}

log_ok() {
  printf '%b[PASS]%b  %s\n' "${C_GREEN}" "${C_RESET}" "$*"
  _append_run_log "PASS" "$*"
}

log_warn() {
  printf '%b[WARN]%b  %s\n' "${C_YELLOW}" "${C_RESET}" "$*" >&2
  _append_run_log "WARN" "$*"
}

log_err() {
  printf '%b[FAIL]%b  %s\n' "${C_RED}" "${C_RESET}" "$*" >&2
  _append_run_log "FAIL" "$*"
}

# Initialize or attach to a maintenance run directory under backup/maintenance/
# Usage: init_run_dir [new|latest]
init_run_dir() {
  local mode="${1:-latest}"
  mkdir -p "${BACKUP_ROOT}"

  if [[ -n "${RUN_DIR}" ]]; then
    mkdir -p "${RUN_DIR}"
  elif [[ "${mode}" == "new" ]]; then
    local ts
    ts="$(date +%Y%m%d-%H%M%S)"
    RUN_DIR="${BACKUP_ROOT}/${ts}"
    mkdir -p "${RUN_DIR}"
    ln -sfn "${RUN_DIR}" "${BACKUP_ROOT}/latest"
  else
    if [[ -L "${BACKUP_ROOT}/latest" && -d "${BACKUP_ROOT}/latest" ]]; then
      RUN_DIR="$(cd "${BACKUP_ROOT}/latest" && pwd -P)"
    else
      local ts
      ts="$(date +%Y%m%d-%H%M%S)"
      RUN_DIR="${BACKUP_ROOT}/${ts}"
      mkdir -p "${RUN_DIR}"
      ln -sfn "${RUN_DIR}" "${BACKUP_ROOT}/latest"
    fi
  fi

  export RUN_DIR
  RUN_LOG="${RUN_DIR}/run.log"
  touch "${RUN_LOG}"
  log_info "Active maintenance run directory: ${RUN_DIR}"
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_warn "DRY_RUN=1 enabled — mutating commands will be printed without executing."
  fi
}

write_stage_marker() {
  local stage="$1"
  local marker="${RUN_DIR}/.${stage}.ok"
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Would write stage marker ${marker}"
    return 0
  fi
  date -Iseconds > "${marker}"
  log_ok "Recorded stage completion marker: ${marker}"
}

require_stage_marker() {
  local stage="$1"
  local hint_cmd="$2"
  local marker="${RUN_DIR}/.${stage}.ok"
  if [[ -f "${marker}" ]]; then
    log_ok "Verified prerequisite stage '${stage}' ($(cat "${marker}"))"
    return 0
  fi
  if [[ "${FORCE_STAGE}" == "1" || "${DRY_RUN}" == "1" ]]; then
    log_warn "Prerequisite marker ${marker} missing, proceeding due to FORCE_STAGE=${FORCE_STAGE} / DRY_RUN=${DRY_RUN}."
    return 0
  fi
  log_err "Prerequisite stage '${stage}' has not completed in ${RUN_DIR}."
  log_err "Run '${hint_cmd}' first (or set FORCE_STAGE=1 to override)."
  exit 1
}

confirm() {
  local prompt="$1"
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Confirmation gate: ${prompt}"
    return 0
  fi
  if [[ "${ASSUME_YES}" == "1" ]]; then
    log_info "[ASSUME_YES=1] Auto-confirmed: ${prompt}"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    log_err "Non-interactive shell without ASSUME_YES=1; refusing destructive step: ${prompt}"
    exit 1
  fi
  local ans=""
  printf '%b[CONFIRM]%b %s [y/N]: ' "${C_YELLOW}${C_BOLD}" "${C_RESET}" "${prompt}"
  read -r ans
  case "${ans}" in
    y|Y|yes|YES) return 0 ;;
    *)
      log_err "Aborted by user."
      exit 1
      ;;
  esac
}

run_cmd() {
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] $*"
    return 0
  fi
  _append_run_log "EXEC" "$*"
  "$@"
}

run_shell() {
  local cmd="$1"
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] bash -c '${cmd}'"
    return 0
  fi
  _append_run_log "EXEC" "${cmd}"
  bash -c "${cmd}"
}

# Read-only SSH command (always executes, even under DRY_RUN=1, for state inspection)
ssh_ro() {
  local host="$1"
  shift
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "${host}" "$@"
}

# Mutating SSH command (skipped when DRY_RUN=1)
ssh_mut() {
  local host="$1"
  shift
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] ssh ${host} \"$*\""
    return 0
  fi
  _append_run_log "SSH" "${host}: $*"
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "${host}" "$@"
}

# Safety guardrail: refuse any operation that could target micro-nas (CT 250) for destruction
assert_not_nas_id() {
  local target_id="$1"
  if [[ "${target_id}" == "${CT_NAS_ID}" ]]; then
    log_err "SAFETY GUARDRAIL TRIGGERED: Refusing destructive action against micro-nas (CT ${CT_NAS_ID})!"
    exit 1
  fi
}

# Lookup the worker-local storage path of a bound local-path PVC
get_local_path_pvc_dir() {
  local namespace="$1"
  local pvc_name="$2"
  local pv_name=""
  pv_name="$(kubectl get pvc "${pvc_name}" -n "${namespace}" -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)"
  if [[ -z "${pv_name}" ]]; then
    return 1
  fi
  kubectl get pv "${pv_name}" -o jsonpath='{.spec.local.path}' 2>/dev/null || true
}

#!/usr/bin/env bash
# ==============================================================================
# Mothership Homelab: Part 1 — Maintenance Pre-Flight Check (Issue #84)
# ==============================================================================
# Strictly READ-ONLY validation of workstation tooling, IaC syntax, SSH/API
# reachability, Proxmox hypervisor storage & ISO integrity, micro-nas NFS export
# parity, and K3s cluster/storage health before starting maintenance.
#
# Writes baseline state + .preflight.ok into backup/maintenance/<timestamp>/.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/maintenance/shared_helpers.sh
source "${SCRIPT_DIR}/shared_helpers.sh"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
SUMMARY_ROWS=()

record_check() {
  local status="$1"
  local area="$2"
  local detail="$3"
  local safe_detail="${detail//|/-}"
  SUMMARY_ROWS+=("| ${status} | ${area} | ${safe_detail} |")
  case "${status}" in
    PASS)
      PASS_COUNT=$((PASS_COUNT + 1))
      log_ok "${area}: ${detail}"
      ;;
    WARN)
      WARN_COUNT=$((WARN_COUNT + 1))
      log_warn "${area}: ${detail}"
      ;;
    FAIL)
      FAIL_COUNT=$((FAIL_COUNT + 1))
      log_err "${area}: ${detail}"
      ;;
  esac
}

init_run_dir "new"
SUMMARY_FILE="${RUN_DIR}/preflight-summary.md"
BASELINE_JSON="${RUN_DIR}/baseline.json"

log_section "1/5 Local Workstation & IaC Validation (Read-Only)"

REQUIRED_BINS=(kubectl helm terraform packer envsubst ssh nc jq sha256sum tar awk sed)
MISSING_BINS=()
for bin in "${REQUIRED_BINS[@]}"; do
  if ! command -v "${bin}" >/dev/null 2>&1; then
    MISSING_BINS+=("${bin}")
  fi
done
if [[ "${#MISSING_BINS[@]}" -eq 0 ]]; then
  record_check "PASS" "CLI Toolchain" "All required binaries present (${REQUIRED_BINS[*]})"
else
  record_check "FAIL" "CLI Toolchain" "Missing binaries on PATH: ${MISSING_BINS[*]}"
fi

GIT_BRANCH="$(git -C "${ROOT_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")"
GIT_DIRTY="$(git -C "${ROOT_DIR}" status --porcelain 2>/dev/null || true)"
if [[ -z "${GIT_DIRTY}" ]]; then
  record_check "PASS" "Git Working Tree" "Clean on branch '${GIT_BRANCH}'"
elif [[ "${ALLOW_DIRTY_GIT:-0}" == "1" ]]; then
  record_check "WARN" "Git Working Tree" "Uncommitted changes present on '${GIT_BRANCH}' (allowed via ALLOW_DIRTY_GIT=1)"
else
  record_check "WARN" "Git Working Tree" "Uncommitted changes present on '${GIT_BRANCH}' — commit or stash before maintenance window"
fi

if [[ -s "${TERRAFORM_DIR}/terraform.tfvars" && -s "${PACKER_DIR}/packer.pkrvars.hcl" ]]; then
  record_check "PASS" "IaC Variable Files" "terraform.tfvars and packer.pkrvars.hcl present"
else
  record_check "FAIL" "IaC Variable Files" "Missing terraform.tfvars or packer.pkrvars.hcl"
fi

if terraform -chdir="${TERRAFORM_DIR}" validate >/dev/null 2>&1 && \
   terraform -chdir="${TERRAFORM_DIR}" plan -refresh=false -input=false >/dev/null 2>&1; then
  record_check "PASS" "Terraform Validate" "Configuration syntax, providers & variable validation rules passed"
else
  record_check "FAIL" "Terraform Validate" "terraform validate or variable validation rules (plan -refresh=false) failed"
fi

if (cd "${PACKER_DIR}" && packer validate -var-file="packer.pkrvars.hcl" "ubuntu-vm-k3s.pkr.hcl" >/dev/null 2>&1); then
  record_check "PASS" "Packer Validate" "ubuntu-vm-k3s.pkr.hcl validated cleanly"
else
  record_check "FAIL" "Packer Validate" "packer validate failed in ${PACKER_DIR}"
fi

# Verify Packer http_bind_address_ip is assigned to a live interface on this workstation
PACKER_BIND_IP="$(grep -E '^\s*http_bind_address_ip\s*=' "${PACKER_DIR}/packer.pkrvars.hcl" 2>/dev/null | head -n 1 | cut -d'=' -f2 | tr -d ' "' || true)"
LOCAL_IPV4S="$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]}' | tr '\n' ' ')"
if [[ -n "${PACKER_BIND_IP}" ]] && grep -qw "${PACKER_BIND_IP}" <<< "${LOCAL_IPV4S}"; then
  record_check "PASS" "Packer HTTP Bind IP" "http_bind_address_ip (${PACKER_BIND_IP}) is active on workstation"
else
  record_check "FAIL" "Packer HTTP Bind IP" "packer.pkrvars.hcl http_bind_address_ip='${PACKER_BIND_IP:-unset}' is not on workstation (active IPs: ${LOCAL_IPV4S:-none})"
fi

TF_PVE_VER="$(grep -A3 'proxmox\s*=' "${TERRAFORM_DIR}/main.tf" | grep 'version' | tr -d ' "' | cut -d'=' -f2 || echo "unknown")"
PKR_PVE_VER="$(grep -A3 'proxmox\s*=' "${PACKER_DIR}/ubuntu-vm-k3s.pkr.hcl" | grep 'version' | tr -d ' "' | cut -d'=' -f2 || echo "unknown")"
record_check "PASS" "Provider Constraints" "Terraform bpg/proxmox (${TF_PVE_VER}), Packer hashicorp/proxmox (${PKR_PVE_VER})"

log_section "2/5 Network, SSH & Privilege Pre-Flight"

for endpoint in "${PVE_IP}:8006:Proxmox-API" "${CONTROL_IP}:6443:K3s-API" "${NAS_IP}:2049:Micro-NAS-NFS"; do
  IFS=':' read -r host_ip port label <<< "${endpoint}"
  if nc -z -w 3 "${host_ip}" "${port}" >/dev/null 2>&1; then
    record_check "PASS" "TCP Reachability (${label})" "${host_ip}:${port} reachable"
  else
    record_check "FAIL" "TCP Reachability (${label})" "${host_ip}:${port} unreachable"
  fi
done

PVE_SSH_OK=0
NAS_SSH_OK=0

check_ssh_target() {
  local label="$1"
  local target="$2"
  local need_sudo="$3"
  local target_ip="${target#*@}"
  local err_out=""

  if err_out="$(ssh_ro "${target}" "true" 2>&1)"; then
    record_check "PASS" "SSH (${label})" "Authenticated cleanly to ${target}"
    if [[ "${need_sudo}" == "1" ]]; then
      if ssh_ro "${target}" "sudo -n true" >/dev/null 2>&1; then
        record_check "PASS" "Passwordless Sudo (${label})" "sudo -n verified on ${target}"
      else
        record_check "FAIL" "Passwordless Sudo (${label})" "sudo -n failed on ${target}"
      fi
    fi
    return 0
  else
    if grep -qi "REMOTE HOST IDENTIFICATION HAS CHANGED" <<< "${err_out}"; then
      record_check "FAIL" "SSH (${label})" "Stale host key for ${target_ip} in ~/.ssh/known_hosts (fix: ssh-keygen -R ${target_ip} && ssh-keyscan -t ed25519 ${target_ip} >> ~/.ssh/known_hosts)"
    else
      record_check "FAIL" "SSH (${label})" "Cannot connect to ${target}: $(tr '\n' ' ' <<< "${err_out}" | cut -c1-140)"
    fi
    return 1
  fi
}

check_ssh_target "mothership" "${PVE_HOST}" "0" && PVE_SSH_OK=1 || true
check_ssh_target "micro-nas" "${NAS_HOST}" "1" && NAS_SSH_OK=1 || true
check_ssh_target "k3s-control-01" "${CONTROL_HOST}" "1" || true
check_ssh_target "k3s-worker-01" "${WORKER_HOST}" "1" || true

log_section "3/5 Proxmox VE Hypervisor, Storage & Golden ISO Audit"

PVE_VERSION="unknown"
PVE_KERNEL="unknown"
NAS_OS="unknown"

if [[ "${PVE_SSH_OK}" == "1" ]]; then
  PVE_VERSION="$(ssh_ro "${PVE_HOST}" "pveversion" 2>/dev/null | tr -d '\r' || echo "unknown")"
  PVE_KERNEL="$(ssh_ro "${PVE_HOST}" "uname -r" 2>/dev/null | tr -d '\r' || echo "unknown")"
  ssh_ro "${PVE_HOST}" "pveversion -v; echo '--- KERNELS ---'; proxmox-boot-tool kernel list 2>/dev/null || dpkg -l 'proxmox-kernel-*' 2>/dev/null || true" \
    > "${RUN_DIR}/baseline-pve.txt" 2>&1 || true
  record_check "PASS" "Hypervisor Baseline" "${PVE_VERSION} (kernel ${PVE_KERNEL})"

  # Audit APT sources (handles both legacy .list and DEB822 .sources with 'Enabled: false')
  ssh_ro "${PVE_HOST}" "
    python3 -c '
import glob
for p in sorted(glob.glob(\"/etc/apt/sources.list*\") + glob.glob(\"/etc/apt/sources.list.d/*\")):
    try:
        txt = open(p).read()
    except IsADirectoryError:
        continue
    if p.endswith(\".sources\"):
        for stanza in txt.split(\"\n\n\"):
            if stanza.strip() and \"Enabled: false\" not in stanza and \"Enabled: no\" not in stanza:
                print(f\"{p}: {stanza.strip()}\")
    else:
        for line in txt.splitlines():
            s = line.strip()
            if s and not s.startswith(\"#\"):
                print(f\"{p}: {s}\")
' 2>/dev/null || grep -rnE '^[^#]' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null || true
  " > "${RUN_DIR}/pve-apt-sources.txt"
  ssh_ro "${PVE_HOST}" "apt list --upgradable 2>/dev/null || true" > "${RUN_DIR}/pve-upgradable.txt"
  UPGRADABLE_COUNT="$(grep -c '/' "${RUN_DIR}/pve-upgradable.txt" || true)"
  if grep -q "enterprise.proxmox.com" "${RUN_DIR}/pve-apt-sources.txt"; then
    record_check "WARN" "Proxmox APT Sources" "enterprise.proxmox.com active (${UPGRADABLE_COUNT} cached upgradable pkgs) — verify subscription or no-subscription repo"
  else
    record_check "PASS" "Proxmox APT Sources" "Sources audited (${UPGRADABLE_COUNT} cached upgradable pkgs logged to pve-upgradable.txt)"
  fi

  # Storage pool capacity checks (KiB from pvesm status)
  PVESM_OUT="$(ssh_ro "${PVE_HOST}" "pvesm status" 2>/dev/null || true)"
  printf '%s\n' "${PVESM_OUT}" > "${RUN_DIR}/pvesm-status.txt"

  check_pool_avail_gib() {
    local pool="$1"
    local min_gib="$2"
    local line=""
    line="$(awk -v p="${pool}" '$1 == p {print $2, $3, $6}' <<< "${PVESM_OUT}")"
    if [[ -z "${line}" ]]; then
      record_check "FAIL" "Storage Pool (${pool})" "Pool '${pool}' missing from pvesm status"
      return
    fi
    local _type status avail_kib avail_gib
    read -r _type status avail_kib <<< "${line}"
    avail_gib=$(( avail_kib / 1024 / 1024 ))
    if [[ "${status}" != "active" ]]; then
      record_check "FAIL" "Storage Pool (${pool})" "Status is '${status}' (expected 'active')"
    elif (( avail_gib < min_gib )); then
      record_check "FAIL" "Storage Pool (${pool})" "Only ${avail_gib} GiB free (minimum ${min_gib} GiB required)"
    else
      record_check "PASS" "Storage Pool (${pool})" "Active with ${avail_gib} GiB free (>= ${min_gib} GiB threshold)"
    fi
  }

  check_pool_avail_gib "local" 15
  check_pool_avail_gib "local-lvm" 20
  check_pool_avail_gib "ext-hdd-storage" 20

  # Verify Ubuntu 26.04.1 ISO exists on Proxmox local:iso and verify SHA256
  ISO_PATH="/var/lib/vz/template/iso/${TARGET_UBUNTU_ISO}"
  if ssh_ro "${PVE_HOST}" "test -s '${ISO_PATH}'"; then
    ISO_BYTES="$(ssh_ro "${PVE_HOST}" "stat -c '%s' '${ISO_PATH}'")"
    ISO_SHA="$(ssh_ro "${PVE_HOST}" "sha256sum '${ISO_PATH}'" | awk '{print $1}')"
    printf '%s  %s\n' "${ISO_SHA}" "${ISO_PATH}" > "${RUN_DIR}/iso.sha256"
    if (( ISO_BYTES < 1000000000 )); then
      record_check "FAIL" "Golden Ubuntu ISO" "${TARGET_UBUNTU_ISO} is suspiciously small (${ISO_BYTES} bytes)"
    elif [[ -n "${EXPECTED_ISO_SHA256}" && "${ISO_SHA}" != "${EXPECTED_ISO_SHA256}" ]]; then
      record_check "FAIL" "Golden Ubuntu ISO" "SHA256 mismatch (got ${ISO_SHA}, expected ${EXPECTED_ISO_SHA256})"
    else
      record_check "PASS" "Golden Ubuntu ISO" "${TARGET_UBUNTU_ISO} present ($(( ISO_BYTES / 1024 / 1024 )) MiB, sha256=${ISO_SHA:0:16}...)"
    fi
  else
    record_check "FAIL" "Golden Ubuntu ISO" "Missing ${ISO_PATH} on ${PVE_HOST}"
  fi

  # Physical 16 GB RAM budget check across guests
  HOST_MEM_MIB="$(ssh_ro "${PVE_HOST}" "awk '/MemTotal/ {printf \"%d\", \$2/1024}' /proc/meminfo")"
  ALLOC_MEM_MIB="$(ssh_ro "${PVE_HOST}" "
    c_mem=\$(qm config ${VM_CONTROL_ID} 2>/dev/null | awk '/^memory:/ {print \$2}')
    w_mem=\$(qm config ${VM_WORKER_ID} 2>/dev/null | awk '/^memory:/ {print \$2}')
    n_mem=\$(pct config ${CT_NAS_ID} 2>/dev/null | awk '/^memory:/ {print \$2}')
    echo \$(( \${c_mem:-0} + \${w_mem:-0} + \${n_mem:-0} ))
  ")"
  HEADROOM_MIB=$(( HOST_MEM_MIB - ALLOC_MEM_MIB ))
  if (( HEADROOM_MIB >= 1800 )); then
    record_check "PASS" "Host RAM Budget" "Allocated ${ALLOC_MEM_MIB} MiB / ${HOST_MEM_MIB} MiB (${HEADROOM_MIB} MiB hypervisor headroom)"
  else
    record_check "WARN" "Host RAM Budget" "Tight hypervisor headroom: ${HEADROOM_MIB} MiB (${ALLOC_MEM_MIB}/${HOST_MEM_MIB} MiB allocated)"
  fi
fi

log_section "4/5 Micro-NAS NFS Export Parity Audit"

if [[ "${NAS_SSH_OK}" == "1" ]]; then
  NAS_OS="$(ssh_ro "${NAS_HOST}" "lsb_release -ds 2>/dev/null || grep PRETTY_NAME /etc/os-release | cut -d= -f2" | tr -d '"\r')"
  LIVE_EXPORTS="$(ssh_ro "${NAS_HOST}" "awk '!/^[[:space:]]*#/ && NF {print \$1}' /etc/exports | sort -u")"
  IAC_EXPORTS="$(grep '>> /etc/exports' "${TERRAFORM_DIR}/micro-nas.tf" | grep -oE '/mnt/export/storage/[a-zA-Z0-9/_-]+' | sort -u)"

  DIFF_EXPORTS="$(comm -3 <(printf '%s\n' "${LIVE_EXPORTS}") <(printf '%s\n' "${IAC_EXPORTS}") || true)"
  if [[ -z "${DIFF_EXPORTS}" ]]; then
    record_check "PASS" "Micro-NAS Exports" "Live /etc/exports on ${NAS_OS} matches micro-nas.tf 1:1"
  else
    record_check "WARN" "Micro-NAS Exports" "Drift detected between live /etc/exports and micro-nas.tf: $(tr '\n\t' ' ' <<< "${DIFF_EXPORTS}")"
  fi
fi

log_section "5/5 Kubernetes Cluster, Workloads & Storage Health"

CONTROL_OS="unknown"
WORKER_OS="unknown"
K3S_VER="unknown"

if kubectl get --raw='/readyz' >/dev/null 2>&1; then
  kubectl get nodes -o wide > "${RUN_DIR}/baseline-nodes.txt"
  kubectl get pods -A -o wide > "${RUN_DIR}/baseline-pods.txt"
  kubectl get pv,pvc -A > "${RUN_DIR}/baseline-storage.txt"

  NOT_READY_NODES="$(kubectl get nodes --no-headers | awk '$2 != "Ready" {print $1}')"
  CONTROL_OS="$(kubectl get node k3s-control-01 -o jsonpath='{.status.nodeInfo.osImage}' 2>/dev/null || echo "unknown")"
  WORKER_OS="$(kubectl get node k3s-worker-01 -o jsonpath='{.status.nodeInfo.osImage}' 2>/dev/null || echo "unknown")"
  K3S_VER="$(kubectl get node k3s-control-01 -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null || echo "unknown")"

  if [[ -z "${NOT_READY_NODES}" ]]; then
    record_check "PASS" "K3s Nodes" "All nodes Ready (control='${CONTROL_OS}', worker='${WORKER_OS}', k3s='${K3S_VER}')"
  else
    record_check "FAIL" "K3s Nodes" "NotReady nodes detected: ${NOT_READY_NODES}"
  fi

  BAD_PODS="$(kubectl get pods -A --no-headers | awk '$4 != "Running" && $4 != "Completed" {print $1"/"$2"("$4")"}')"
  if [[ -z "${BAD_PODS}" ]]; then
    record_check "PASS" "Pod Health" "All cluster pods Running/Completed"
  else
    record_check "FAIL" "Pod Health" "Unhealthy pods: $(tr '\n' ' ' <<< "${BAD_PODS}")"
  fi

  STALE_PVS="$(kubectl get pv --no-headers | awk '$5 != "Bound" {print $1"("$5")"}')"
  UNBOUND_PVCS="$(kubectl get pvc -A --no-headers | awk '$3 != "Bound" {print $1"/"$2"("$3")"}')"
  if [[ -z "${STALE_PVS}" && -z "${UNBOUND_PVCS}" ]]; then
    record_check "PASS" "PV / PVC Health" "All PVs and PVCs cleanly Bound"
  else
    record_check "WARN" "PV / PVC Health" "Non-Bound storage objects: PVs=[${STALE_PVS:-none}] PVCs=[${UNBOUND_PVCS:-none}] (will be handled in maintenance-backup)"
  fi

  WARN_EVENTS="$(kubectl get events -A --field-selector type!=Normal --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if [[ "${WARN_EVENTS}" == "0" ]]; then
    record_check "PASS" "Cluster Events" "0 active Warning events"
  else
    record_check "WARN" "Cluster Events" "${WARN_EVENTS} non-Normal events present in cluster event buffer"
  fi
else
  record_check "FAIL" "K3s API" "kubectl get --raw=/readyz failed"
fi

# Save machine-readable baseline JSON for Part 4 (post_check.sh) before/after comparison
jq -n \
  --arg ts "$(date -Iseconds)" \
  --arg pve_version "${PVE_VERSION}" \
  --arg pve_kernel "${PVE_KERNEL}" \
  --arg nas_os "${NAS_OS}" \
  --arg control_os "${CONTROL_OS}" \
  --arg worker_os "${WORKER_OS}" \
  --arg k3s_version "${K3S_VER}" \
  '{
    captured_at: $ts,
    mothership: { pve_version: $pve_version, kernel: $pve_kernel },
    micro_nas: { os: $nas_os },
    k3s_control_01: { os: $control_os, k3s: $k3s_version },
    k3s_worker_01: { os: $worker_os, k3s: $k3s_version }
  }' > "${BASELINE_JSON}"

# shellcheck disable=SC2016
{
  printf '# 🔍 Maintenance Pre-Flight Summary\n\n'
  printf -- '- **Run Directory**: `%s`\n' "${RUN_DIR}"
  printf -- '- **Timestamp**: `%s`\n' "$(date -Iseconds)"
  printf -- '- **Results**: `%d PASS` | `%d WARN` | `%d FAIL`\n\n' "${PASS_COUNT}" "${WARN_COUNT}" "${FAIL_COUNT}"
  printf '| Status | Check | Detail |\n'
  printf '| :--- | :--- | :--- |\n'
  for row in "${SUMMARY_ROWS[@]}"; do
    printf '%s\n' "${row}"
  done
} > "${SUMMARY_FILE}"

log_section "Pre-Flight Gate Verdict"
log_info "Summary written to ${SUMMARY_FILE}"
log_info "Scorecard: ${PASS_COUNT} PASS | ${WARN_COUNT} WARN | ${FAIL_COUNT} FAIL"

if (( FAIL_COUNT > 0 )); then
  log_err "Pre-flight check FAILED with ${FAIL_COUNT} blocking issue(s). Resolve blockers and re-run 'make maintenance-preflight'."
  exit 1
fi

write_stage_marker "preflight"
log_ok "Pre-flight PASSED. Next step: 'make maintenance-backup'"

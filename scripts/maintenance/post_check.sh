#!/usr/bin/env bash
# ==============================================================================
# Mothership Homelab: Part 4 — Post-Upgrade Clean & Status Check (Issue #84)
# ==============================================================================
# Performs post-upgrade housekeeping (completed jobs/pods, stale PVs, retired
# kernels while preserving 1 fallback kernel, SSH host keys) and executes full
# cluster, storage, MetalLB, DNS, HTTPS/TLS ingress, and WireGuard health gates.
#
# Generates backup/maintenance/<run>/sitrep.md and exits non-zero on any failed
# gate (printing exact rollback commands).
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/maintenance/shared_helpers.sh
source "${SCRIPT_DIR}/shared_helpers.sh"

SKIP_CLEAN="${SKIP_CLEAN:-0}"

init_run_dir "latest"
require_stage_marker "upgrade" "make maintenance-upgrade"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
GATE_ROWS=()

record_gate() {
  local status="$1"
  local gate="$2"
  local detail="$3"
  local safe_detail="${detail//|/-}"
  GATE_ROWS+=("| ${status} | ${gate} | ${safe_detail} |")
  case "${status}" in
    PASS)
      PASS_COUNT=$((PASS_COUNT + 1))
      log_ok "${gate}: ${detail}"
      ;;
    WARN)
      WARN_COUNT=$((WARN_COUNT + 1))
      log_warn "${gate}: ${detail}"
      ;;
    FAIL)
      FAIL_COUNT=$((FAIL_COUNT + 1))
      log_err "${gate}: ${detail}"
      ;;
  esac
}

if [[ "${SKIP_CLEAN}" != "1" ]]; then
  log_section "1/4 Post-Upgrade Cleanup"

  # 1. Remove Completed / Failed pod records (e.g., helm-install-traefik-* jobs)
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] kubectl delete pod -A --field-selector=status.phase==Succeeded --ignore-not-found"
    log_info "[DRY-RUN] kubectl delete pod -A --field-selector=status.phase==Failed --ignore-not-found"
  else
    kubectl delete pod -A --field-selector=status.phase==Succeeded --ignore-not-found >/dev/null 2>&1 || true
    kubectl delete pod -A --field-selector=status.phase==Failed --ignore-not-found >/dev/null 2>&1 || true
  fi
  log_ok "Pruned Completed and Failed pod records."

  # 2. Check for leftover Released / Failed PVs
  STALE_PVS="$(kubectl get pv --no-headers 2>/dev/null | awk '$5 == "Released" || $5 == "Failed" {print $1}')"
  if [[ -n "${STALE_PVS}" ]]; then
    log_warn "Found stale PV(s) after upgrade: $(tr '\n' ' ' <<< "${STALE_PVS}")"
    confirm "Delete stale Released/Failed PV(s)?"
    while IFS= read -r pv; do
      [[ -z "${pv}" ]] && continue
      run_cmd kubectl delete pv "${pv}"
    done <<< "${STALE_PVS}"
  fi

  # 3. Autoremove retired packages/kernels on mothership (Debian APT keeps current + previous fallback kernel)
  if ssh_ro "${PVE_HOST}" "true" >/dev/null 2>&1; then
    ssh_mut "${PVE_HOST}" "DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y && apt-get clean"
    INSTALLED_KERNELS="$(ssh_ro "${PVE_HOST}" "dpkg-query -W -f='\${Package} (\${Status})\n' 'proxmox-kernel-[0-9]*' 2>/dev/null | grep 'install ok installed' | awk '{print \$1}' | tr '\n' ' '" || true)"
    log_ok "Cleaned mothership APT packages. Installed kernels retained: ${INSTALLED_KERNELS:-unknown}"
  fi

  # 4. Ensure SSH known_hosts entries for K3s nodes are clean and current
  for node_ip in "${CONTROL_IP}" "${WORKER_IP}"; do
    if ! ssh_ro "gman@${node_ip}" "true" >/dev/null 2>&1; then
      if [[ "${DRY_RUN}" == "1" ]]; then
        log_info "[DRY-RUN] Refresh ~/.ssh/known_hosts entry for ${node_ip}"
      else
        ssh-keygen -R "${node_ip}" >/dev/null 2>&1 || true
        ssh-keyscan -T 5 -t ed25519 "${node_ip}" >> "${HOME}/.ssh/known_hosts" 2>/dev/null || true
      fi
    fi
  done
else
  log_info "SKIP_CLEAN=1 set — skipping mutating post-upgrade cleanup."
fi

log_section "2/4 Fleet Version Parity (Before vs. After)"

BASELINE_JSON="${RUN_DIR}/baseline.json"
PRE_PVE="n/a"
PRE_KERNEL="n/a"
PRE_NAS_OS="n/a"
PRE_CTRL_OS="n/a"
PRE_WORK_OS="n/a"
PRE_K3S="n/a"

if [[ -f "${BASELINE_JSON}" ]]; then
  PRE_PVE="$(jq -r '.mothership.pve_version // "n/a"' "${BASELINE_JSON}")"
  PRE_KERNEL="$(jq -r '.mothership.kernel // "n/a"' "${BASELINE_JSON}")"
  PRE_NAS_OS="$(jq -r '.micro_nas.os // "n/a"' "${BASELINE_JSON}")"
  PRE_CTRL_OS="$(jq -r '.k3s_control_01.os // "n/a"' "${BASELINE_JSON}")"
  PRE_WORK_OS="$(jq -r '.k3s_worker_01.os // "n/a"' "${BASELINE_JSON}")"
  PRE_K3S="$(jq -r '.k3s_control_01.k3s // "n/a"' "${BASELINE_JSON}")"
fi

POST_PVE="$(ssh_ro "${PVE_HOST}" "pveversion" 2>/dev/null | tr -d '\r' || echo "unreachable")"
POST_KERNEL="$(ssh_ro "${PVE_HOST}" "uname -r" 2>/dev/null | tr -d '\r' || echo "unreachable")"
POST_NAS_OS="$(ssh_ro "${NAS_HOST}" "lsb_release -ds 2>/dev/null || grep PRETTY_NAME /etc/os-release | cut -d= -f2" 2>/dev/null | tr -d '"\r' || echo "unreachable")"
POST_CTRL_OS="$(kubectl get node k3s-control-01 -o jsonpath='{.status.nodeInfo.osImage}' 2>/dev/null || echo "unreachable")"
POST_WORK_OS="$(kubectl get node k3s-worker-01 -o jsonpath='{.status.nodeInfo.osImage}' 2>/dev/null || echo "unreachable")"
POST_K3S="$(kubectl get node k3s-control-01 -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null || echo "unreachable")"

if [[ "${POST_PVE}" != "unreachable" && "${POST_KERNEL}" != "unreachable" ]]; then
  record_gate "PASS" "mothership Hypervisor" "${POST_PVE}, kernel ${POST_KERNEL} (was: ${PRE_PVE}, ${PRE_KERNEL})"
else
  record_gate "FAIL" "mothership Hypervisor" "Unable to query pveversion/uname on ${PVE_HOST}"
fi

UPGRADE_STAGE="$(cat "${RUN_DIR}/.upgrade.stage" 2>/dev/null || echo "all")"
if [[ "${POST_CTRL_OS}" == *"${TARGET_UBUNTU_RELEASE}"* && "${POST_WORK_OS}" == *"${TARGET_UBUNTU_RELEASE}"* ]]; then
  record_gate "PASS" "K3s Node OS Target" "control='${POST_CTRL_OS}', worker='${POST_WORK_OS}', k3s='${POST_K3S}'"
elif [[ "${UPGRADE_STAGE}" == "host" ]]; then
  record_gate "WARN" "K3s Node OS Target" "Host-only upgrade ran; VMs still on control='${POST_CTRL_OS}', worker='${POST_WORK_OS}'"
else
  record_gate "FAIL" "K3s Node OS Target" "Expected Ubuntu ${TARGET_UBUNTU_RELEASE}*, found control='${POST_CTRL_OS}', worker='${POST_WORK_OS}'"
fi

log_section "3/4 Cluster, Resource Budgets, Storage & Networking Gates"

# Nodes Ready
NOT_READY="$(kubectl get nodes --no-headers 2>/dev/null | awk '$2 != "Ready" {print $1}')"
if [[ -z "${NOT_READY}" ]] && kubectl get node k3s-control-01 k3s-worker-01 >/dev/null 2>&1; then
  record_gate "PASS" "Cluster Nodes" "k3s-control-01 & k3s-worker-01 Ready"
else
  record_gate "FAIL" "Cluster Nodes" "Nodes not ready: ${NOT_READY:-missing}"
fi

# Pods Running (wait up to 120s for freshly scheduled containers to pass readiness probes)
UNHEALTHY_PODS=""
for _ in $(seq 1 24); do
  UNHEALTHY_PODS="$(kubectl get pods -A --no-headers 2>/dev/null | awk '
    $4 != "Running" && $4 != "Completed" { print $1"/"$2"("$4")"; next }
    $4 == "Running" {
      split($3, r, "/");
      if (r[1] != r[2]) print $1"/"$2"("r[1]"/"r[2]")";
    }
  ')"
  [[ -z "${UNHEALTHY_PODS}" ]] && break
  sleep 5
done
if [[ -z "${UNHEALTHY_PODS}" ]]; then
  TOTAL_RUNNING="$(kubectl get pods -A --no-headers 2>/dev/null | awk '$4 == "Running"' | wc -l | tr -d ' ')"
  record_gate "PASS" "Workload Readiness" "${TOTAL_RUNNING}/${TOTAL_RUNNING} Running pods have all containers Ready"
else
  record_gate "FAIL" "Workload Readiness" "Degraded pods: $(tr '\n' ' ' <<< "${UNHEALTHY_PODS}")"
fi

# PV / PVC status
UNBOUND_STORAGE="$(kubectl get pvc -A --no-headers 2>/dev/null | awk '$3 != "Bound" {print $1"/"$2"("$3")"}')"
if [[ -z "${UNBOUND_STORAGE}" ]]; then
  BOUND_COUNT="$(kubectl get pvc -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  record_gate "PASS" "Persistent Storage" "${BOUND_COUNT}/${BOUND_COUNT} PVCs Bound"
else
  record_gate "FAIL" "Persistent Storage" "Unbound PVCs: $(tr '\n' ' ' <<< "${UNBOUND_STORAGE}")"
fi

# Micro-NAS NFS port + /etc/exports parity
if nc -z -w 3 "${NAS_IP}" 2049 >/dev/null 2>&1; then
  LIVE_EXPORTS="$(ssh_ro "${NAS_HOST}" "awk '!/^[[:space:]]*#/ && NF {print \$1}' /etc/exports | sort -u" 2>/dev/null || true)"
  IAC_EXPORTS="$(grep '>> /etc/exports' "${TERRAFORM_DIR}/micro-nas.tf" | grep -oE '/mnt/export/storage/[a-zA-Z0-9/_-]+' | sort -u)"
  DIFF_EXP="$(comm -3 <(printf '%s\n' "${LIVE_EXPORTS}") <(printf '%s\n' "${IAC_EXPORTS}") || true)"
  if [[ -z "${DIFF_EXP}" ]]; then
    record_gate "PASS" "Micro-NAS NFS" "${NAS_IP}:2049 online; /etc/exports matches micro-nas.tf 1:1"
  else
    record_gate "WARN" "Micro-NAS NFS" "${NAS_IP}:2049 online, export drift: $(tr '\n\t' ' ' <<< "${DIFF_EXP}")"
  fi
else
  record_gate "FAIL" "Micro-NAS NFS" "${NAS_IP}:2049 unreachable"
fi

# Node memory budget via metrics-server
if TOP_OUT="$(kubectl top nodes --no-headers 2>/dev/null)"; then
  CTRL_MEM="$(awk '$1 == "k3s-control-01" {print $4" ("$5")"}' <<< "${TOP_OUT}")"
  WORK_MEM="$(awk '$1 == "k3s-worker-01" {print $4" ("$5")"}' <<< "${TOP_OUT}")"
  CTRL_PCT="$(awk '$1 == "k3s-control-01" {gsub("%","",$5); print $5}' <<< "${TOP_OUT}")"
  WORK_PCT="$(awk '$1 == "k3s-worker-01" {gsub("%","",$5); print $5}' <<< "${TOP_OUT}")"
  if (( ${CTRL_PCT:-0} <= 90 && ${WORK_PCT:-0} <= 85 )); then
    record_gate "PASS" "Memory Budgets" "control=${CTRL_MEM}, worker=${WORK_MEM}"
  else
    record_gate "WARN" "Memory Budgets" "High memory pressure: control=${CTRL_MEM}, worker=${WORK_MEM}"
  fi
else
  record_gate "WARN" "Memory Budgets" "metrics-server not ready yet for 'kubectl top nodes'"
fi

# MetalLB LoadBalancer VIPs & Pi-hole DNS query
TRAEFIK_LB="$(kubectl get svc traefik -n kube-system -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
PIHOLE_LB="$(kubectl get svc pihole-loadbalancer-service -n networking -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
VAULT_LB="$(kubectl get svc vaultwarden-loadbalancer-service -n networking -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"

if [[ "${TRAEFIK_LB}" == "${TRAEFIK_VIP}" && "${PIHOLE_LB}" == "${PIHOLE_VIP}" && "${VAULT_LB}" == "${VAULTWARDEN_VIP}" ]]; then
  record_gate "PASS" "MetalLB VIPs" "traefik=${TRAEFIK_LB}, pihole=${PIHOLE_LB}, vaultwarden=${VAULT_LB}"
else
  record_gate "FAIL" "MetalLB VIPs" "Unexpected VIPs: traefik='${TRAEFIK_LB}' pihole='${PIHOLE_LB}' vaultwarden='${VAULT_LB}'"
fi

if nc -z -w 3 "${PIHOLE_VIP}" 53 >/dev/null 2>&1; then
  record_gate "PASS" "Pi-hole DNS Service" "Listening on ${PIHOLE_VIP}:53"
else
  record_gate "FAIL" "Pi-hole DNS Service" "${PIHOLE_VIP}:53 unreachable"
fi

log_section "4/4 HTTPS Ingress, TLS & Application-Specific Probes"

# Probe every Ingress host via Traefik VIP
INGRESS_HOSTS="$(kubectl get ingress -A -o jsonpath='{range .items[*]}{range .spec.rules[*]}{.host}{"\n"}{end}{end}' 2>/dev/null | sort -u | sed '/^$/d')"
ING_PASS=0
ING_TOTAL=0
FAILED_HOSTS=()

while IFS= read -r host; do
  [[ -z "${host}" ]] && continue
  ING_TOTAL=$((ING_TOTAL + 1))
  probe_path="/"
  [[ "${host}" == pihole.* ]] && probe_path="/admin/"

  resp_file="$(mktemp)"
  http_code="$(curl -sk -o "${resp_file}" -w '%{http_code}' --max-time 10 --resolve "${host}:443:${TRAEFIK_VIP}" "https://${host}${probe_path}" || echo "000")"
  resp_body="$(head -c 64 "${resp_file}" 2>/dev/null || true)"
  rm -f "${resp_file}"

  if [[ "${http_code}" == "000" ]] || (( http_code >= 500 )); then
    FAILED_HOSTS+=("${host}(HTTP ${http_code})")
  elif [[ "${http_code}" == "404" && "${resp_body}" == "404 page not found"* ]]; then
    FAILED_HOSTS+=("${host}(Traefik-unrouted-404)")
  else
    ING_PASS=$((ING_PASS + 1))
  fi
done <<< "${INGRESS_HOSTS}"

if (( ING_TOTAL > 0 && ING_PASS == ING_TOTAL )); then
  record_gate "PASS" "HTTPS Ingress Routes" "${ING_PASS}/${ING_TOTAL} hosts responding healthy via ${TRAEFIK_VIP}:443"
else
  record_gate "FAIL" "HTTPS Ingress Routes" "${ING_PASS}/${ING_TOTAL} healthy; failing: ${FAILED_HOSTS[*]:-no ingresses found}"
fi

# Check TLS certificate issuer on Traefik (detect default self-signed fallback cert)
FIRST_HOST="$(head -n 1 <<< "${INGRESS_HOSTS}")"
if [[ -n "${FIRST_HOST}" ]] && command -v openssl >/dev/null 2>&1; then
  CERT_ISSUER="$(timeout 6 openssl s_client -connect "${TRAEFIK_VIP}:443" -servername "${FIRST_HOST}" </dev/null 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null || true)"
  if grep -qi "TRAEFIK DEFAULT CERT" <<< "${CERT_ISSUER}"; then
    record_gate "WARN" "Traefik TLS Cert" "${FIRST_HOST} is serving TRAEFIK DEFAULT CERT (ACME challenge pending or acme.json missing)"
  elif [[ -n "${CERT_ISSUER}" ]]; then
    record_gate "PASS" "Traefik TLS Cert" "${FIRST_HOST} serving valid certificate (${CERT_ISSUER#issuer=})"
  fi
fi

# NordLynx WireGuard wg0 tunnel check inside media-acquisition-pod
MEDIA_POD="$(kubectl get pod -n media -l app=media-acquisition -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -n "${MEDIA_POD}" ]]; then
  WG_DUMP="$(kubectl exec -n media "${MEDIA_POD}" -c nordlynx -- wg show wg0 dump 2>/dev/null | tail -n +2 | head -n 1 || true)"
  if [[ -n "${WG_DUMP}" ]]; then
    WG_HANDSHAKE="$(awk '{print $5}' <<< "${WG_DUMP}")"
    NOW_EPOCH="$(date +%s)"
    if [[ "${WG_HANDSHAKE}" =~ ^[0-9]+$ ]] && (( WG_HANDSHAKE > 0 && (NOW_EPOCH - WG_HANDSHAKE) < 300 )); then
      record_gate "PASS" "NordLynx WireGuard" "wg0 active in ${MEDIA_POD} (handshake $((NOW_EPOCH - WG_HANDSHAKE))s ago)"
    else
      record_gate "WARN" "NordLynx WireGuard" "wg0 present in ${MEDIA_POD}, handshake age > 300s or pending"
    fi
  else
    record_gate "FAIL" "NordLynx WireGuard" "wg0 interface missing or down in ${MEDIA_POD}"
  fi
else
  record_gate "FAIL" "NordLynx WireGuard" "No media-acquisition pod found in 'media' namespace"
fi

# Capture Makefile status outputs for the sitrep artifact
INFRA_STATUS_OUT="$(make -C "${ROOT_DIR}" --no-print-directory infra-status 2>&1 || true)"
APPS_STATUS_OUT="$(make -C "${ROOT_DIR}" --no-print-directory apps-status 2>&1 || true)"

SITREP_FILE="${RUN_DIR}/sitrep.md"
# shellcheck disable=SC2016
{
  printf '# 🛸 Mothership Post-Maintenance Sitrep\n\n'
  printf -- '- **Run Directory**: `%s`\n' "${RUN_DIR}"
  printf -- '- **Completed At**: `%s`\n' "$(date -Iseconds)"
  printf -- '- **Health Gates**: `%d PASS` | `%d WARN` | `%d FAIL`\n\n' "${PASS_COUNT}" "${WARN_COUNT}" "${FAIL_COUNT}"

  printf '## 1. Before vs. After Fleet Version Matrix\n\n'
  printf '| Node | Role / IP | Before Maintenance | After Maintenance |\n'
  printf '| :--- | :--- | :--- | :--- |\n'
  printf '| **mothership** | Hypervisor (`%s`) | `%s` (`%s`) | `%s` (`%s`) |\n' "${PVE_IP}" "${PRE_PVE}" "${PRE_KERNEL}" "${POST_PVE}" "${POST_KERNEL}"
  printf '| **micro-nas** | LXC `CT %s` (`%s`) | `%s` | `%s` |\n' "${CT_NAS_ID}" "${NAS_IP}" "${PRE_NAS_OS}" "${POST_NAS_OS}"
  printf '| **k3s-control-01** | VM `%s` (`%s`) | `%s` (`%s`) | `%s` (`%s`) |\n' "${VM_CONTROL_ID}" "${CONTROL_IP}" "${PRE_CTRL_OS}" "${PRE_K3S}" "${POST_CTRL_OS}" "${POST_K3S}"
  printf '| **k3s-worker-01** | VM `%s` (`%s`) | `%s` (`%s`) | `%s` (`%s`) |\n\n' "${VM_WORKER_ID}" "${WORKER_IP}" "${PRE_WORK_OS}" "${PRE_K3S}" "${POST_WORK_OS}" "${POST_K3S}"

  printf '## 2. Health Gate Scorecard\n\n'
  printf '| Status | Gate | Detail |\n'
  printf '| :--- | :--- | :--- |\n'
  for row in "${GATE_ROWS[@]}"; do
    printf '%s\n' "${row}"
  done

  printf '\n## 3. Makefile Status Snapshots\n\n'
  printf '### `make infra-status`\n```text\n%s\n```\n\n' "${INFRA_STATUS_OUT}"
  printf '### `make apps-status`\n```text\n%s\n```\n' "${APPS_STATUS_OUT}"
} > "${SITREP_FILE}"

log_section "Post-Upgrade Sitrep Verdict"
log_info "Sitrep report saved to ${SITREP_FILE}"
log_info "Scorecard: ${PASS_COUNT} PASS | ${WARN_COUNT} WARN | ${FAIL_COUNT} FAIL"

if (( FAIL_COUNT > 0 )); then
  log_err "Post-upgrade verification detected ${FAIL_COUNT} failed gate(s)!"
  printf '\n%b--- ROLLBACK QUICK REFERENCE ---%b\n' "${C_YELLOW}${C_BOLD}" "${C_RESET}" >&2
  printf '1. Proxmox Kernel Rollback (on %s):\n' "${PVE_HOST}" >&2
  printf '     proxmox-boot-tool kernel list && proxmox-boot-tool kernel pin %s && systemctl reboot\n' "${PRE_KERNEL}" >&2
  printf '2. K3s VM Rollback from vzdump (on %s):\n' "${PVE_HOST}" >&2
  printf '     ls -lt /var/lib/vz/dump/vzdump-qemu-*\n' >&2
  printf '     qm destroy %s --purge && qmrestore /var/lib/vz/dump/<vzdump-100-archive> %s --storage local-lvm\n' "${VM_CONTROL_ID}" "${VM_CONTROL_ID}" >&2
  printf '     qm destroy %s --purge && qmrestore /var/lib/vz/dump/<vzdump-210-archive> %s --storage local-lvm\n' "${VM_WORKER_ID}" "${VM_WORKER_ID}" >&2
  printf '3. Restore local kubeconfig & Terraform state:\n' >&2
  printf '     cp %s/artifacts/iac/kubeconfig.bak ~/.kube/config\n' "${RUN_DIR}" >&2
  printf '     cp %s/artifacts/iac/terraform.tfstate %s/terraform.tfstate\n' "${RUN_DIR}" "${TERRAFORM_DIR}" >&2
  exit 1
fi

write_stage_marker "postcheck"
log_ok "All post-upgrade health gates PASSED!"

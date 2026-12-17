#!/usr/bin/env bash
# ==============================================================================
# Mothership Homelab: Part 2 — Backup & Pre-Upgrade Cleanup (Issue #84)
# ==============================================================================
# Exports IaC state, Proxmox /etc/pve, micro-nas configs, and non-NFS VM-local
# K3s state (Pi-hole hostPath, Traefik acme.json, Uptime Kuma SQLite DB, Grafana
# state), creates Proxmox vzdump rollback archives, and performs safe pre-upgrade
# housekeeping.
#
# Requires .preflight.ok and writes .backup.ok + artifacts/manifest.sha256.
# ==============================================================================
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/maintenance/shared_helpers.sh
source "${SCRIPT_DIR}/shared_helpers.sh"

init_run_dir "latest"
require_stage_marker "preflight" "make maintenance-preflight"

ARTIFACT_DIR="${RUN_DIR}/artifacts"
IAC_BACKUP_DIR="${ARTIFACT_DIR}/iac"
mkdir -p "${ARTIFACT_DIR}" "${IAC_BACKUP_DIR}"
chmod 700 "${ARTIFACT_DIR}" "${IAC_BACKUP_DIR}"

UPTIME_KUMA_SCALED_DOWN=0
restore_uptime_kuma_on_exit() {
  if [[ "${UPTIME_KUMA_SCALED_DOWN}" == "1" && "${DRY_RUN}" != "1" ]]; then
    log_warn "Restoring deployment/uptime-kuma replicas=1 via exit trap..."
    kubectl scale deployment/uptime-kuma -n networking --replicas=1 >/dev/null 2>&1 || true
  fi
}
trap restore_uptime_kuma_on_exit EXIT

archive_remote_dir() {
  local host="$1"
  local remote_parent="$2"
  local remote_entry="$3"
  local dest_tgz="$4"
  local use_sudo="${5:-1}"

  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Archive ${host}:${remote_parent}/${remote_entry} -> ${dest_tgz}"
    return 0
  fi

  local sudo_prefix=""
  [[ "${use_sudo}" == "1" ]] && sudo_prefix="sudo "

  ssh_ro "${host}" "${sudo_prefix}tar -czf - -C '${remote_parent}' '${remote_entry}'" > "${dest_tgz}"
  if ! tar -tzf "${dest_tgz}" >/dev/null 2>&1; then
    log_err "Archive integrity check failed for ${dest_tgz}"
    exit 1
  fi
  log_ok "Archived ${host}:${remote_parent}/${remote_entry} -> $(basename "${dest_tgz}") ($(du -h "${dest_tgz}" | awk '{print $1}'))"
}

log_section "1/4 Local IaC, Hypervisor & Micro-NAS Config Backups"

for src_rel in \
  "terraform/vm_provisioning/terraform.tfstate" \
  "terraform/vm_provisioning/terraform.tfvars" \
  "terraform/vm_provisioning/packer-k3s/packer.pkrvars.hcl"; do
  src_path="${ROOT_DIR}/${src_rel}"
  if [[ -f "${src_path}" ]]; then
    run_cmd cp -p "${src_path}" "${IAC_BACKUP_DIR}/$(basename "${src_path}")"
    log_ok "Backed up $(basename "${src_path}")"
  fi
done

if [[ -f "${HOME}/.kube/config" ]]; then
  run_cmd cp -p "${HOME}/.kube/config" "${IAC_BACKUP_DIR}/kubeconfig.bak"
  log_ok "Backed up ~/.kube/config -> artifacts/iac/kubeconfig.bak"
fi

# Proxmox /etc/pve and /etc/network/interfaces
if [[ "${DRY_RUN}" == "1" ]]; then
  log_info "[DRY-RUN] Archive ${PVE_HOST}:/etc/pve + /etc/network/interfaces -> mothership-pve-configs.tar.gz"
else
  ssh_ro "${PVE_HOST}" "tar -czf - /etc/pve /etc/network/interfaces 2>/dev/null" > "${ARTIFACT_DIR}/mothership-pve-configs.tar.gz"
  tar -tzf "${ARTIFACT_DIR}/mothership-pve-configs.tar.gz" >/dev/null
  log_ok "Archived mothership /etc/pve & network interfaces ($(du -h "${ARTIFACT_DIR}/mothership-pve-configs.tar.gz" | awk '{print $1}'))"
fi

# Micro-NAS /etc/exports and Syncthing config (supports both ~/.local/state/syncthing and ~/.config/syncthing, excluding index-*.db caches)
if [[ "${DRY_RUN}" == "1" ]]; then
  log_info "[DRY-RUN] Archive ${NAS_HOST}:/etc/exports + syncthing config -> micro-nas-configs.tar.gz"
else
  ssh_ro "${NAS_HOST}" "
    paths=(/etc/exports)
    [[ -d /home/gman/.local/state/syncthing ]] && paths+=(/home/gman/.local/state/syncthing)
    [[ -d /home/gman/.config/syncthing ]] && paths+=(/home/gman/.config/syncthing)
    sudo tar -czf - --exclude='index-*.db' \"\${paths[@]}\" 2>/dev/null
  " > "${ARTIFACT_DIR}/micro-nas-configs.tar.gz"
  tar -tzf "${ARTIFACT_DIR}/micro-nas-configs.tar.gz" >/dev/null
  log_ok "Archived micro-nas /etc/exports & Syncthing config ($(du -h "${ARTIFACT_DIR}/micro-nas-configs.tar.gz" | awk '{print $1}'))"
fi

log_section "2/4 Non-NFS K3s Local Volume Backups (VM-Local State)"

# 1. Pi-hole hostPath (/var/data/pihole/config on k3s-worker-01)
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Archive ${WORKER_HOST}:/var/data/pihole/config -> ${ARTIFACT_DIR}/pihole-hostpath.tar.gz"
  elif ssh_ro "${WORKER_HOST}" "sudo test -d /var/data/pihole/config" 2>/dev/null; then
    archive_remote_dir "${WORKER_HOST}" "/var/data/pihole" "config" "${ARTIFACT_DIR}/pihole-hostpath.tar.gz" "1"
  else
    log_warn "Pi-hole hostPath /var/data/pihole/config not found (or ${WORKER_HOST} unreachable); skipping."
  fi

# 2. Traefik ACME TLS store (kube-system/traefik local-path PVC)
TRAEFIK_LOCAL_DIR="$(get_local_path_pvc_dir "kube-system" "traefik" || true)"
if [[ -n "${TRAEFIK_LOCAL_DIR}" ]]; then
  archive_remote_dir "${WORKER_HOST}" "$(dirname "${TRAEFIK_LOCAL_DIR}")" "$(basename "${TRAEFIK_LOCAL_DIR}")" \
    "${ARTIFACT_DIR}/traefik-pvc.tar.gz" "1"
else
  log_warn "kube-system/traefik local-path PVC not found; skipping acme.json export."
fi

# 3. Uptime Kuma SQLite DB (scale to 0 cleanly before archiving SQLite WAL/DB)
KUMA_LOCAL_DIR="$(get_local_path_pvc_dir "networking" "uptime-kuma-pvc" || true)"
if [[ -n "${KUMA_LOCAL_DIR}" ]]; then
  KUMA_ORIG_REPLICAS="$(kubectl get deployment uptime-kuma -n networking -o jsonpath='{.spec.replicas}' 2>/dev/null || echo "1")"
  if [[ "${KUMA_ORIG_REPLICAS}" != "0" ]]; then
    log_info "Scaling deployment/uptime-kuma to 0 for consistent SQLite backup..."
    run_cmd kubectl scale deployment/uptime-kuma -n networking --replicas=0
    UPTIME_KUMA_SCALED_DOWN=1
    if [[ "${DRY_RUN}" != "1" ]]; then
      kubectl wait --for=delete pod -l app=uptime-kuma -n networking --timeout=90s >/dev/null 2>&1 || sleep 5
    fi
  fi

  archive_remote_dir "${WORKER_HOST}" "$(dirname "${KUMA_LOCAL_DIR}")" "$(basename "${KUMA_LOCAL_DIR}")" \
    "${ARTIFACT_DIR}/uptime-kuma-pvc.tar.gz" "1"

  if [[ "${UPTIME_KUMA_SCALED_DOWN}" == "1" ]]; then
    log_info "Restoring deployment/uptime-kuma to replicas=${KUMA_ORIG_REPLICAS}..."
    run_cmd kubectl scale deployment/uptime-kuma -n networking --replicas="${KUMA_ORIG_REPLICAS}"
    UPTIME_KUMA_SCALED_DOWN=0
    if [[ "${DRY_RUN}" != "1" ]]; then
      kubectl rollout status deployment/uptime-kuma -n networking --timeout=120s
    fi
  fi
else
  log_warn "networking/uptime-kuma-pvc local-path directory not found; skipping."
fi

# 4. Grafana local-path PVC + declarative ConfigMap dashboard parity check
GRAFANA_LOCAL_DIR="$(get_local_path_pvc_dir "monitoring" "promstack-grafana" || true)"
if [[ -n "${GRAFANA_LOCAL_DIR}" ]]; then
  archive_remote_dir "${WORKER_HOST}" "$(dirname "${GRAFANA_LOCAL_DIR}")" "$(basename "${GRAFANA_LOCAL_DIR}")" \
    "${ARTIFACT_DIR}/grafana-pvc.tar.gz" "1"
  DECL_DASH_COUNT="$(kubectl get configmap -n monitoring -l grafana_dashboard=1 --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  log_info "Declarative Grafana dashboard ConfigMaps in 'monitoring' namespace: ${DECL_DASH_COUNT} (archived PVC as fallback)"
fi

# 5. Monitoring CRDs (Prometheus Operator & Alloy CRDs not bundled in static prometheus-stack.yaml)
if [[ "${DRY_RUN}" == "1" ]]; then
  log_info "[DRY-RUN] Export monitoring.coreos.com & monitoring.grafana.com CRDs -> monitoring-crds.json"
elif kubectl get --raw='/readyz' >/dev/null 2>&1; then
  kubectl get crd -o json | jq '
    .items |= map(
      select(.metadata.name | test("(monitoring\\.coreos\\.com|monitoring\\.grafana\\.com)$"))
      | del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.generation, .metadata.managedFields, .status)
    )
  ' > "${ARTIFACT_DIR}/monitoring-crds.json"
  log_ok "Exported $(jq '.items | length' "${ARTIFACT_DIR}/monitoring-crds.json") monitoring CRDs -> monitoring-crds.json"
fi

# 6. Loki local-path PVC (ephemeral logs — accepted loss unless BACKUP_LOKI=1)
if [[ "${BACKUP_LOKI}" == "1" ]]; then
  LOKI_LOCAL_DIR="$(get_local_path_pvc_dir "monitoring" "storage-my-loki-0" || true)"
  if [[ -n "${LOKI_LOCAL_DIR}" ]]; then
    archive_remote_dir "${WORKER_HOST}" "$(dirname "${LOKI_LOCAL_DIR}")" "$(basename "${LOKI_LOCAL_DIR}")" \
      "${ARTIFACT_DIR}/loki-pvc.tar.gz" "1"
  fi
else
  log_info "Skipping Loki log chunk archive (accepted ephemeral loss; set BACKUP_LOKI=1 to include)."
fi

# Generate SHA256 checksum manifest for all exported artifacts
if [[ "${DRY_RUN}" != "1" ]]; then
  (
    cd "${ARTIFACT_DIR}"
    find . -type f ! -name 'manifest.sha256' -print0 | sort -z | xargs -0 sha256sum > manifest.sha256
    sha256sum -c manifest.sha256 >/dev/null
  )
  log_ok "Verified artifact checksums in ${ARTIFACT_DIR}/manifest.sha256"
fi

log_section "3/4 Proxmox Hypervisor Rollback Snapshots (vzdump)"

if [[ "${SKIP_VZDUMP}" == "1" ]]; then
  log_warn "SKIP_VZDUMP=1 set — skipping Proxmox vzdump archive creation."
else
  log_info "Pruning unused containerd image layers & trimming guest filesystems before vzdump..."
  ssh_mut "${CONTROL_HOST}" "sudo k3s crictl rmi --prune >/dev/null 2>&1 || true; sudo fstrim -av >/dev/null 2>&1 || true"
  ssh_mut "${WORKER_HOST}" "sudo k3s crictl rmi --prune >/dev/null 2>&1 || true; sudo fstrim -av >/dev/null 2>&1 || true"

  confirm "Create Proxmox vzdump snapshot backups for VM ${VM_CONTROL_ID}, VM ${VM_WORKER_ID}, and CT ${CT_NAS_ID} on storage 'local'?"
  ssh_mut "${PVE_HOST}" \
    "vzdump ${VM_CONTROL_ID} ${VM_WORKER_ID} ${CT_NAS_ID} --storage local --mode snapshot --compress zstd --prune-backups 'keep-last=${KEEP_VZDUMPS}'"
  if [[ "${DRY_RUN}" != "1" ]]; then
    ssh_ro "${PVE_HOST}" "ls -lh /var/lib/vz/dump/vzdump-* 2>/dev/null | tail -n 10" | tee "${RUN_DIR}/vzdump-inventory.txt"
    PVE_ROOT_FREE_GIB="$(ssh_ro "${PVE_HOST}" "df -BG --output=avail /var/lib/vz | tail -n 1 | tr -dc '0-9'")"
    if (( ${PVE_ROOT_FREE_GIB:-0} < 10 )); then
      log_err "mothership root storage 'local' has only ${PVE_ROOT_FREE_GIB} GiB free after vzdump (< 10 GiB safety floor for dist-upgrade)!"
      exit 1
    fi
    log_ok "Proxmox vzdump rollback archives verified (${PVE_ROOT_FREE_GIB} GiB free remaining on 'local')."
  fi
fi

log_section "4/4 Pre-Upgrade Housekeeping & Safe Cleanup"

# 1. Clean Completed / Failed / Evicted pods
COMPLETED_PODS="$(kubectl get pods -A --field-selector=status.phase==Succeeded --no-headers 2>/dev/null | wc -l | tr -d ' ')"
FAILED_PODS="$(kubectl get pods -A --field-selector=status.phase==Failed --no-headers 2>/dev/null | wc -l | tr -d ' ')"
if (( COMPLETED_PODS > 0 || FAILED_PODS > 0 )); then
  log_info "Pruning ${COMPLETED_PODS} Succeeded and ${FAILED_PODS} Failed pod record(s)..."
  run_cmd kubectl delete pod -A --field-selector=status.phase==Succeeded --ignore-not-found
  run_cmd kubectl delete pod -A --field-selector=status.phase==Failed --ignore-not-found
fi

# 2. Prune Released / Failed PVs (never touches Bound PVs)
RELEASED_PVS="$(kubectl get pv --no-headers 2>/dev/null | awk '$5 == "Released" || $5 == "Failed" {print $1}')"
if [[ -n "${RELEASED_PVS}" ]]; then
  log_warn "Found non-Bound PersistentVolume(s): $(tr '\n' ' ' <<< "${RELEASED_PVS}")"
  confirm "Delete Released/Failed PersistentVolume metadata object(s) listed above?"
  while IFS= read -r pv; do
    [[ -z "${pv}" ]] && continue
    run_cmd kubectl delete pv "${pv}"
  done <<< "${RELEASED_PVS}"
else
  log_ok "No Released or Failed PersistentVolumes to prune."
fi

# 3. Clean stale APT caches and auto-removable packages on mothership & micro-nas
log_info "Running apt-get autoremove & clean on mothership and micro-nas..."
ssh_mut "${PVE_HOST}" "DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y && apt-get clean"
ssh_mut "${NAS_HOST}" "sudo DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y && sudo apt-get clean"

# 4. Wipe local Packer cache artifacts
if [[ -d "${PACKER_DIR}/packer_cache" ]]; then
  run_cmd rm -rf "${PACKER_DIR}/packer_cache"
  log_ok "Cleared local Packer cache."
fi

# 5. Rotate old backup/maintenance/* run directories (keep latest KEEP_RUNS, never delete current RUN_DIR)
mapfile -t OLD_RUNS < <(find "${BACKUP_ROOT}" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort -r | tail -n +"$((KEEP_RUNS + 1))")
for old_dir in "${OLD_RUNS[@]}"; do
  if [[ -n "${old_dir}" && "${old_dir}" != "${RUN_DIR}" ]]; then
    log_info "Rotating old maintenance run directory: ${old_dir}"
    run_cmd rm -rf "${old_dir}"
  fi
done

write_stage_marker "backup"
log_ok "Backup & pre-upgrade cleanup COMPLETE. Next step: 'make maintenance-upgrade' (or STAGE=host / STAGE=vms)"

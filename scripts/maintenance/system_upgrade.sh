#!/usr/bin/env bash
# ==============================================================================
# Mothership Homelab: Part 3 — Host & K3s VM Upgrade Orchestrator (Issue #84)
# ==============================================================================
# Subcommands:
#   host : Gracefully drain/stop guests, run Proxmox VE dist-upgrade + reboot on
#          mothership, and patch micro-nas (CT 250) in-place.
#   vms  : Re-bake Golden Template ID 777 (Ubuntu 26.04.1 LTS), run TARGETED
#          destruction of compute VMs (never touching micro-nas CT 250), clone
#          fresh VMs via Terraform, restore local-path/hostPath state, and
#          re-hydrate the K3s infrastructure + application stack.
#   all  : Execute 'host' followed immediately by 'vms' (default).
#
# Requires .backup.ok and writes .upgrade.ok.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/maintenance/shared_helpers.sh
source "${SCRIPT_DIR}/shared_helpers.sh"

STAGE="${1:-${STAGE:-all}}"
case "${STAGE}" in
  host|vms|all) ;;
  *)
    log_err "Invalid upgrade stage '${STAGE}'. Expected: host | vms | all"
    exit 1
    ;;
esac

init_run_dir "latest"
require_stage_marker "backup" "make maintenance-backup"

# Hard safety assertions: compute IDs must NEVER collide with micro-nas (CT 250)
assert_not_nas_id "${VM_CONTROL_ID}"
assert_not_nas_id "${VM_WORKER_ID}"
assert_not_nas_id "${TEMPLATE_VM_ID}"

ARTIFACT_DIR="${RUN_DIR}/artifacts"

wait_for_tcp() {
  local host_ip="$1"
  local port="$2"
  local label="$3"
  local timeout_sec="${4:-300}"

  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Wait up to ${timeout_sec}s for ${label} (${host_ip}:${port})"
    return 0
  fi

  local elapsed=0
  log_info "Waiting for ${label} (${host_ip}:${port}) to come online (timeout ${timeout_sec}s)..."
  while (( elapsed < timeout_sec )); do
    if nc -z -w 3 "${host_ip}" "${port}" >/dev/null 2>&1; then
      log_ok "${label} (${host_ip}:${port}) is online after ${elapsed}s."
      return 0
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done

  log_err "Timed out after ${timeout_sec}s waiting for ${label} (${host_ip}:${port})"
  return 1
}

refresh_ssh_host_key() {
  local ip="$1"
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Refresh ~/.ssh/known_hosts entry for ${ip}"
    return 0
  fi
  ssh-keygen -R "${ip}" >/dev/null 2>&1 || true
  ssh-keyscan -T 5 -t ed25519 "${ip}" >> "${HOME}/.ssh/known_hosts" 2>/dev/null || true
  log_ok "Refreshed SSH host key for ${ip} in ~/.ssh/known_hosts"
}

restore_local_pvc_archive() {
  local namespace="$1"
  local pvc_name="$2"
  local deploy_kind_name="$3"
  local archive_file="$4"
  local chown_spec="${5:-}"

  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Restore $(basename "${archive_file}") -> ${namespace}/${pvc_name} (scale ${deploy_kind_name} 0 -> extract -> 1)"
    return 0
  fi

  if [[ ! -f "${archive_file}" ]]; then
    log_warn "Backup archive ${archive_file} not present; skipping restore for ${namespace}/${pvc_name}."
    return 0
  fi

  log_info "Waiting for PVC ${namespace}/${pvc_name} to bind..."
  for _ in $(seq 1 36); do
    pvc_phase="$(kubectl get pvc "${pvc_name}" -n "${namespace}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [[ "${pvc_phase}" == "Bound" ]] && break
    sleep 5
  done

  local target_dir=""
  target_dir="$(get_local_path_pvc_dir "${namespace}" "${pvc_name}" || true)"
  if [[ -z "${target_dir}" ]]; then
    log_err "Could not resolve worker local-path directory for ${namespace}/${pvc_name}"
    return 1
  fi

  log_info "Scaling ${deploy_kind_name} (-n ${namespace}) to 0 before restoring data into ${target_dir}..."
  kubectl scale "${deploy_kind_name}" -n "${namespace}" --replicas=0
  sleep 5

  ssh_ro "${WORKER_HOST}" "sudo mkdir -p '${target_dir}' && sudo tar -xzf - --strip-components=1 -C '${target_dir}'" < "${archive_file}"
  if [[ -n "${chown_spec}" ]]; then
    ssh_ro "${WORKER_HOST}" "sudo chown -R '${chown_spec}' '${target_dir}'"
  fi
  if [[ "${pvc_name}" == "traefik" ]]; then
    ssh_ro "${WORKER_HOST}" "sudo find '${target_dir}' -name 'acme.json' -exec chmod 600 {} +"
  fi

  kubectl scale "${deploy_kind_name}" -n "${namespace}" --replicas=1
  kubectl rollout status "${deploy_kind_name}" -n "${namespace}" --timeout=180s
  log_ok "Restored $(basename "${archive_file}") into ${namespace}/${pvc_name}"
}

run_host_upgrade() {
  log_section "Stage 1 (host): Proxmox VE Hypervisor & Micro-NAS Upgrade"

  confirm "Drain K3s, shut down guests (210 -> 100 -> 250), run 'apt-get dist-upgrade', and REBOOT mothership (${PVE_IP})?"

  if kubectl get --raw='/readyz' >/dev/null 2>&1; then
    log_info "Cordoning and draining k3s-worker-01..."
    run_cmd kubectl cordon k3s-worker-01 || true
    run_cmd kubectl drain k3s-worker-01 --ignore-daemonsets --delete-emptydir-data --force --timeout=120s || true
  fi

  log_info "Gracefully shutting down Proxmox guests (VM ${VM_WORKER_ID} -> VM ${VM_CONTROL_ID} -> CT ${CT_NAS_ID})..."
  ssh_mut "${PVE_HOST}" "
    set -e
    if qm status ${VM_WORKER_ID} | grep -q running; then qm shutdown ${VM_WORKER_ID} --timeout 120 || qm stop ${VM_WORKER_ID}; fi
    if qm status ${VM_CONTROL_ID} | grep -q running; then qm shutdown ${VM_CONTROL_ID} --timeout 120 || qm stop ${VM_CONTROL_ID}; fi
    if pct status ${CT_NAS_ID} | grep -q running; then pct shutdown ${CT_NAS_ID} --timeout 60 || pct stop ${CT_NAS_ID}; fi
    qm status ${VM_WORKER_ID} | grep -q stopped
    qm status ${VM_CONTROL_ID} | grep -q stopped
    pct status ${CT_NAS_ID} | grep -q stopped
  "
  log_ok "All guests cleanly stopped."

  PRE_BOOT_ID=""
  if [[ "${DRY_RUN}" != "1" ]]; then
    PRE_BOOT_ID="$(ssh_ro "${PVE_HOST}" "cat /proc/sys/kernel/random/boot_id" | tr -d '\r\n')"
  fi

  # Strictly enforce AGENT.md Section 7: NEVER use 'apt upgrade' on Proxmox VE!
  log_info "Running Proxmox VE dist-upgrade on ${PVE_HOST}..."
  ssh_mut "${PVE_HOST}" \
    "DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y -o Dpkg::Options::='--force-confdef' -o Dpkg::Options::='--force-confold'"

  log_info "Triggering reboot on mothership (${PVE_HOST}, pre-reboot boot_id=${PRE_BOOT_ID:-dry-run})..."
  ssh_mut "${PVE_HOST}" "nohup bash -c 'sleep 2 && systemctl reboot' >/dev/null 2>&1 &" || true

  if [[ "${DRY_RUN}" != "1" ]]; then
    log_info "Waiting for mothership (${PVE_IP}) to complete reboot and report a new kernel boot_id..."
    local reboot_elapsed=0
    local cur_boot_id=""
    sleep 10
    while (( reboot_elapsed < 420 )); do
      if nc -z -w 3 "${PVE_IP}" 22 >/dev/null 2>&1; then
        cur_boot_id="$(ssh_ro "${PVE_HOST}" "cat /proc/sys/kernel/random/boot_id" 2>/dev/null | tr -d '\r\n' || true)"
        if [[ -n "${cur_boot_id}" && "${cur_boot_id}" != "${PRE_BOOT_ID}" ]]; then
          log_ok "Confirmed fresh kernel boot_id (${cur_boot_id}) after $((reboot_elapsed + 10))s."
          break
        fi
      fi
      sleep 5
      reboot_elapsed=$((reboot_elapsed + 5))
    done
    if [[ -z "${cur_boot_id}" || "${cur_boot_id}" == "${PRE_BOOT_ID}" ]]; then
      log_err "Timed out waiting for mothership (${PVE_IP}) to reboot into a new boot_id!"
      exit 1
    fi
  else
    wait_for_tcp "${PVE_IP}" "22" "mothership SSH" 360
  fi

  wait_for_tcp "${PVE_IP}" "8006" "Proxmox VE API" 180

  if [[ "${DRY_RUN}" != "1" ]]; then
    NEW_PVE="$(ssh_ro "${PVE_HOST}" "pveversion")"
    NEW_KRN="$(ssh_ro "${PVE_HOST}" "uname -r")"
    log_ok "mothership back online: ${NEW_PVE} | kernel ${NEW_KRN}"
    ssh_ro "${PVE_HOST}" "pvesm status && ip link show vmbr0 >/dev/null"
  fi

  log_info "Ensuring micro-nas (CT ${CT_NAS_ID}) is started and patched..."
  ssh_mut "${PVE_HOST}" "pct status ${CT_NAS_ID} | grep -q running || pct start ${CT_NAS_ID}"
  wait_for_tcp "${NAS_IP}" "22" "micro-nas SSH" 120

  ssh_mut "${NAS_HOST}" \
    "sudo DEBIAN_FRONTEND=noninteractive apt-get update && sudo DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y -o Dpkg::Options::='--force-confdef' -o Dpkg::Options::='--force-confold' && sudo exportfs -rav && sudo systemctl is-active --quiet nfs-server"
  wait_for_tcp "${NAS_IP}" "2049" "micro-nas NFS" 60
  log_ok "micro-nas (CT ${CT_NAS_ID}) patched and serving NFS exports."

  # If operator ran ONLY 'STAGE=host', bring existing K3s VMs back online cleanly
  if [[ "${STAGE}" == "host" ]]; then
    log_info "STAGE=host only: starting existing K3s VMs (${VM_CONTROL_ID}, ${VM_WORKER_ID})..."
    ssh_mut "${PVE_HOST}" "
      qm status ${VM_CONTROL_ID} | grep -q running || qm start ${VM_CONTROL_ID}
      sleep 10
      qm status ${VM_WORKER_ID} | grep -q running || qm start ${VM_WORKER_ID}
    "
    wait_for_tcp "${CONTROL_IP}" "6443" "k3s-control-01 K8s API" 180
    run_cmd make -C "${ROOT_DIR}" wait-for-cluster
    run_cmd kubectl uncordon k3s-worker-01 || true
    log_ok "Host upgrade complete and existing K3s cluster resumed."
  fi
}

run_vms_upgrade() {
  log_section "Stage 2 (vms): Bake Ubuntu 26.04.1 Template & Rebuild K3s VMs"

  confirm "Re-bake Template ID ${TEMPLATE_VM_ID} (Ubuntu 26.04.1 LTS) and destroy/re-clone K3s compute VMs (${VM_CONTROL_ID}, ${VM_WORKER_ID}) while preserving micro-nas (CT ${CT_NAS_ID})?"

  wait_for_tcp "${NAS_IP}" "2049" "micro-nas NFS" 60

  # Free 10 GiB of physical RAM on the 16 GB hypervisor before spinning up Packer's 2 GiB build VM
  # (merely stops VM 210 without destroying it yet, so rollback is instant if p-build fails)
  if [[ "${SKIP_PACKER_BUILD:-0}" != "1" ]]; then
    if [[ "${DRY_RUN}" == "1" ]]; then
      log_info "[DRY-RUN] Drain and stop VM ${VM_WORKER_ID} (if running) to free 10 GiB RAM for Packer build"
    elif ssh_ro "${PVE_HOST}" "qm status ${VM_WORKER_ID}" 2>/dev/null | grep -q running; then
      log_info "Draining and stopping k3s-worker-01 (VM ${VM_WORKER_ID}) to free 10 GiB RAM for Packer build..."
      if kubectl get --raw='/readyz' >/dev/null 2>&1; then
        kubectl cordon k3s-worker-01 >/dev/null 2>&1 || true
        kubectl drain k3s-worker-01 --ignore-daemonsets --delete-emptydir-data --force --timeout=120s || true
      fi
      ssh_mut "${PVE_HOST}" "qm shutdown ${VM_WORKER_ID} --timeout 120 || qm stop ${VM_WORKER_ID}"
      log_ok "k3s-worker-01 stopped (10 GiB RAM freed on mothership; VM disk preserved until Packer build succeeds)."
    fi
  fi

  # 1. Remove old Packer template ID 777 so Packer can bake fresh Ubuntu 26.04.1 template
  if [[ "${SKIP_PACKER_BUILD:-0}" == "1" ]]; then
    log_info "SKIP_PACKER_BUILD=1 set — reusing freshly baked VM Template ID ${TEMPLATE_VM_ID}."
  else
    log_info "Rotating existing VM Template ID ${TEMPLATE_VM_ID} on mothership (if present)..."
    assert_not_nas_id "${TEMPLATE_VM_ID}"
    ssh_mut "${PVE_HOST}" "if qm status ${TEMPLATE_VM_ID} >/dev/null 2>&1; then qm destroy ${TEMPLATE_VM_ID} --purge; fi"

    log_info "Baking fresh Ubuntu 26.04.1 LTS golden template (ID ${TEMPLATE_VM_ID}) via Packer..."
    run_cmd make -C "${ROOT_DIR}" p-build
  fi

  # 2. Targeted destruction & re-provisioning of stateless compute VMs ONLY (never destroy-all!)
  if [[ "${SKIP_VM_PROVISION:-0}" == "1" ]]; then
    log_info "SKIP_VM_PROVISION=1 set — reusing already provisioned Ubuntu 26.04.1 K3s VMs."
  else
    log_info "Destroying old K3s worker and control-plane VMs via targeted Makefile helpers..."
    run_cmd make -C "${ROOT_DIR}" destroy-workers
    run_cmd make -C "${ROOT_DIR}" destroy-manager

    # 3. Verify Terraform plan touches ONLY compute resources and leaves micro_nas untouched
    log_info "Validating Terraform compute plan (verifying micro_nas is untouched)..."
    if [[ "${DRY_RUN}" != "1" ]]; then
      terraform -chdir="${TERRAFORM_DIR}" validate
      PLAN_TXT="${RUN_DIR}/infra-rebuild-plan.txt"
      terraform -chdir="${TERRAFORM_DIR}" plan -no-color \
        -target=proxmox_virtual_environment_vm.k3s_control \
        -target=proxmox_virtual_environment_vm.k3s_worker \
        -target=proxmox_virtual_environment_container.micro_nas > "${PLAN_TXT}"
      if grep -E 'proxmox_virtual_environment_container\.micro_nas.*(destroyed|replaced)' "${PLAN_TXT}"; then
        log_err "SAFETY ABORT: Terraform plan indicates micro_nas would be destroyed or replaced! Check ${PLAN_TXT}."
        exit 1
      fi
      log_ok "Terraform plan verified safe (micro_nas untouched)."
    fi

    log_info "Provisioning Ubuntu 26.04.1 LTS K3s VMs from Template ${TEMPLATE_VM_ID}..."
    run_cmd make -C "${ROOT_DIR}" t-apply-infra
  fi

  # 4. Wait for SSH on rebuilt VMs, refresh host keys, and pull fresh kubeconfig
  wait_for_tcp "${CONTROL_IP}" "22" "k3s-control-01 SSH" 240
  wait_for_tcp "${WORKER_IP}" "22" "k3s-worker-01 SSH" 240
  refresh_ssh_host_key "${CONTROL_IP}"
  refresh_ssh_host_key "${WORKER_IP}"

  wait_for_tcp "${CONTROL_IP}" "6443" "k3s-control-01 K8s API" 240

  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Fetch /etc/rancher/k3s/k3s.yaml from ${CONTROL_HOST} -> ~/.kube/config"
  else
    log_info "Fetching fresh K3s kubeconfig from ${CONTROL_HOST}..."
    mkdir -p "${HOME}/.kube"
    for _ in $(seq 1 30); do
      if ssh_ro "${CONTROL_HOST}" "sudo test -s /etc/rancher/k3s/k3s.yaml"; then
        break
      fi
      sleep 3
    done
    ssh_ro "${CONTROL_HOST}" "sudo cat /etc/rancher/k3s/k3s.yaml" \
      | sed "s|https://127.0.0.1:6443|https://${CONTROL_IP}:6443|g" > "${HOME}/.kube/config"
    chmod 600 "${HOME}/.kube/config"
    log_ok "Installed fresh ~/.kube/config pointing to https://${CONTROL_IP}:6443"
  fi

  run_cmd make -C "${ROOT_DIR}" wait-for-cluster

  if [[ "${DRY_RUN}" != "1" ]]; then
    # Sync the fresh control-plane K10<CA-HASH>::server:<secret> node-token to k3s-worker-01
    # (a rebuilt control plane generates a new cluster CA, invalidating previous K10 CA prefixes)
    log_info "Syncing fresh control-plane K10 CA node-token onto k3s-worker-01..."
    python3 - "${CONTROL_HOST}" "${WORKER_HOST}" "${CONTROL_IP}" "${TERRAFORM_DIR}/terraform.tfvars" <<'PY'
import re, subprocess, sys
ctrl_host, work_host, ctrl_ip, tfvars_path = sys.argv[1:5]
tok = subprocess.check_output(["ssh", "-o", "BatchMode=yes", ctrl_host, "sudo cat /var/lib/rancher/k3s/server/node-token"], text=True).strip()
if tok.startswith("K10"):
    cfg = f'server: "https://{ctrl_ip}:6443"\ntoken: "{tok}"\nnode-name: "k3s-worker-01"\n'
    subprocess.run(
        ["ssh", "-o", "BatchMode=yes", work_host,
         "sudo tee /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.cloudinit /etc/rancher/k3s/config.yaml.bak >/dev/null && "
         "sudo chmod 0600 /etc/rancher/k3s/config.yaml /etc/rancher/k3s/config.yaml.cloudinit /etc/rancher/k3s/config.yaml.bak && "
         "sudo systemctl restart k3s-agent"],
        input=cfg, text=True, check=True
    )
    txt = open(tfvars_path).read()
    new_txt, n = re.subn(r'^(\s*k3s_share_token\s*=\s*)"[^"]*"', lambda m: m.group(1) + f'"{tok}"', txt, count=1, flags=re.M)
    if n == 1:
        open(tfvars_path, "w").write(new_txt)
PY

    log_info "Waiting for k3s-worker-01 to join cluster and report Ready..."
    for _ in $(seq 1 48); do
      if kubectl get node k3s-worker-01 2>/dev/null | grep -qw "Ready"; then
        break
      fi
      sleep 5
    done
    kubectl wait --for=condition=Ready node/k3s-control-01 node/k3s-worker-01 --timeout=120s
    kubectl uncordon k3s-worker-01 >/dev/null 2>&1 || true
    kubectl taint nodes k3s-control-01 node-role.kubernetes.io/control-plane=true:NoSchedule --overwrite
    kubectl label nodes -l '!node-role.kubernetes.io/control-plane' node-role.kubernetes.io/worker=worker --overwrite
    log_ok "Both K3s nodes Ready with control-plane NoSchedule taint and worker role label."
  fi

  # 5. Restore Pi-hole hostPath onto fresh k3s-worker-01 BEFORE deploying workloads
  if [[ "${DRY_RUN}" == "1" ]]; then
    log_info "[DRY-RUN] Restore pihole-hostpath.tar.gz -> ${WORKER_HOST}:/var/data/pihole/config"
  elif [[ -f "${ARTIFACT_DIR}/pihole-hostpath.tar.gz" ]]; then
    log_info "Restoring Pi-hole hostPath data onto ${WORKER_HOST}:/var/data/pihole/config..."
    ssh_ro "${WORKER_HOST}" "sudo mkdir -p /var/data/pihole && sudo tar -xzf - -C /var/data/pihole && sudo chown -R 1000:1000 /var/data/pihole/config" \
      < "${ARTIFACT_DIR}/pihole-hostpath.tar.gz"
    log_ok "Restored Pi-hole hostPath configuration."
  fi

  # 6. Pre-create functional namespaces, inject Terraform secrets, install MetalLB & Core Infra
  log_info "Creating functional namespaces (networking, media, monitoring) for secret injection..."
  for ns in networking media monitoring; do
    run_shell "kubectl create namespace ${ns} --dry-run=client -o yaml | kubectl apply -f -"
  done

  log_info "Injecting Kubernetes Secrets & ConfigMaps via Terraform (make t-apply-k3s)..."
  run_cmd make -C "${ROOT_DIR}" t-apply-k3s

  log_info "Deploying MetalLB (${METALLB_VERSION}) controller & speakers..."
  run_cmd kubectl apply -f "https://raw.githubusercontent.com/metallb/metallb/${METALLB_VERSION}/config/manifests/metallb-native.yaml"
  if [[ "${DRY_RUN}" != "1" ]]; then
    kubectl rollout status deployment/controller -n metallb-system --timeout=180s
    kubectl wait --for=condition=Ready pod -l app=metallb -n metallb-system --timeout=180s
  fi

  log_info "Applying core cluster infrastructure (MetalLB pool, Traefik DNS, Cloudflared, test namespaces)..."
  run_cmd make -C "${ROOT_DIR}" infra-up

  # Restore Traefik acme.json so wildcard/DNS TLS certs resume without Let's Encrypt rate-limiting
  restore_local_pvc_archive "kube-system" "traefik" "deployment/traefik" "${ARTIFACT_DIR}/traefik-pvc.tar.gz"

  # 7. Deploy Observability & Production Applications
  if [[ -f "${ARTIFACT_DIR}/monitoring-crds.json" ]]; then
    log_info "Installing Prometheus Operator & Alloy CRDs before monitoring manifests..."
    run_cmd kubectl apply --server-side --force-conflicts -f "${ARTIFACT_DIR}/monitoring-crds.json"
  fi
  log_info "Deploying Observability stack (make grafana-up)..."
  run_cmd make -C "${ROOT_DIR}" grafana-up

  log_info "Deploying active production application workloads..."
  run_cmd make -C "${ROOT_DIR}" pihole-up homepage-up vaultwarden-up uptime-kuma-up plex-up media-sync-up jarvis-up

  # Restore Uptime Kuma SQLite database into newly bound local-path PVC (preserve root:root archive ownership)
  restore_local_pvc_archive "networking" "uptime-kuma-pvc" "deployment/uptime-kuma" "${ARTIFACT_DIR}/uptime-kuma-pvc.tar.gz"
}

if [[ "${STAGE}" == "host" || "${STAGE}" == "all" ]]; then
  run_host_upgrade
fi

if [[ "${STAGE}" == "vms" || "${STAGE}" == "all" ]]; then
  run_vms_upgrade
fi

if [[ "${DRY_RUN}" != "1" ]]; then
  printf '%s\n' "${STAGE}" > "${RUN_DIR}/.upgrade.stage"
fi
write_stage_marker "upgrade"
log_ok "Upgrade stage '${STAGE}' COMPLETE. Next step: 'make maintenance-postcheck'"

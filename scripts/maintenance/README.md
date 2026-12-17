# 🛠️ Mothership Maintenance & Upgrade Pipeline

Automated 4-stage Bash + `Makefile` maintenance pipeline ([Issue #84](https://github.com/ManuelSaleta/homelab/issues/84)) for upgrading the physical **Proxmox VE hypervisor (`mothership`)**, patching **`micro-nas` (`CT 250`)**, and immutably rebuilding the **K3s compute VMs (`k3s-control-01`, `k3s-worker-01`)** from a freshly baked Packer golden template (**ID `777`**) with zero data loss.

```mermaid
flowchart LR
  A["1. preflight_check.sh<br/>(read-only audit)"] --> B["2. backup_cleanup.sh<br/>(exports + vzdump)"]
  B --> C["3. system_upgrade.sh<br/>(STAGE=host | vms | all)"]
  C --> D["4. post_check.sh<br/>(cleanup + sitrep gates)"]
```

---

## 1. Script Inventory & Makefile Targets

| Script | Makefile Target | Mutates? | Purpose |
| :--- | :--- | :--- | :--- |
| `shared_helpers.sh` | *(sourced library)* | No | Logging, `backup/maintenance/<timestamp>/` run-dir & stage markers, `DRY_RUN` / `ASSUME_YES` helpers, SSH wrappers, and `CT 250` destruction guardrail |
| `preflight_check.sh` | `make maintenance-preflight` | No | Read-only audit of CLI tools, Terraform/Packer validation, Packer `:8688` bind IP, SSH/sudo, Proxmox pools, ISO SHA256, RAM headroom, NFS export parity, and K3s health |
| `backup_cleanup.sh` | `make maintenance-backup` | Yes | Archives IaC configs, `/etc/pve`, `micro-nas` configs, non-NFS K3s volumes (`Pi-hole`, `Traefik`, `Uptime Kuma`, `Grafana`), monitoring CRDs, and Proxmox `vzdump` snapshots |
| `system_upgrade.sh` | `make maintenance-upgrade [STAGE=x]` | **Destructive** | `STAGE=host`: Proxmox `dist-upgrade` + reboot + `micro-nas` patch. `STAGE=vms`: Packer Template `777` bake + targeted VM rebuild + K3s stack & PVC re-hydration |
| `post_check.sh` | `make maintenance-postcheck` | Yes (cleanup) | Prunes completed pods/APT caches (keeping fallback kernel), compares before/after versions, and validates 12 cluster/DNS/HTTPS/TLS/WireGuard health gates into `sitrep.md` |

### Environment Flags

| Variable | Default | Description |
| :--- | :--- | :--- |
| `STAGE` | `all` | Upgrade scope for `maintenance-upgrade`: `host`, `vms`, or `all` |
| `DRY_RUN` | `0` | Set `DRY_RUN=1` to print all mutating commands without executing them |
| `ASSUME_YES` | `0` | Set `ASSUME_YES=1` to auto-confirm interactive prompts |
| `SKIP_PACKER_BUILD` | `0` | Set `SKIP_PACKER_BUILD=1` in `STAGE=vms` to reuse an already baked Template `777` |
| `SKIP_VM_PROVISION` | `0` | Set `SKIP_VM_PROVISION=1` in `STAGE=vms` to resume K3s re-hydration on already cloned VMs |
| `SKIP_VZDUMP` | `0` | Set `SKIP_VZDUMP=1` in `maintenance-backup` to skip Proxmox `vzdump` creation |
| `SKIP_CLEAN` | `0` | Set `SKIP_CLEAN=1` in `maintenance-postcheck` to run read-only health gates without cleanup |
| `BACKUP_LOKI` | `0` | Set `BACKUP_LOKI=1` in `maintenance-backup` to archive Loki log chunks (skipped by default) |

---

## 2. Chronological Maintenance & Upgrade Runbook

This runbook records the exact chronological command sequence executed during the **Proxmox VE `9.2.11 → 9.3.1` + Ubuntu `24.04 → 26.04.1 LTS` + K3s `v1.36.2 → v1.37.3`** maintenance window, along with **why** each command was run, so future operators can replicate the entire upgrade deterministically.

---

### Phase 0: Initial Cluster Sitrep & Drift Cleanup

Before starting maintenance, establish a clean baseline across K3s, `mothership` (`192.168.1.200`), and `micro-nas` (`192.168.1.250`).

```bash
# 1. Query networking & application workloads via Makefile helpers
make infra-status
make apps-status

# 2. Audit node OS versions, resource headroom, storage claims, and recent Warning events
kubectl get nodes -o wide
kubectl top nodes
kubectl get pods -A -o wide
kubectl get pv,pvc -A
kubectl get events -A --field-selector type!=Normal --sort-by='.lastTimestamp' | tail -n 25

# 3. Verify hypervisor (:8006) and micro-nas NFS (:2049) TCP reachability
nc -zv -w 2 192.168.1.200 8006
nc -zv -w 2 192.168.1.250 2049
```

**Why:** Confirms all deployed pods are healthy before touching infrastructure and surfaces any orphaned Kubernetes `Released` PVs or `/etc/exports` drift on `micro-nas`.

If any stale `Released` PV or unreferenced NFS export exists (for example, the retired `media-staging-pv` / `/mnt/export/storage/media-sync/staging` share), clean it before taking backups so `micro-nas` matches `terraform/vm_provisioning/micro-nas.tf` 1:1:

```bash
# Inspect and prune orphaned Released PV metadata in K3s (Retain policy does not delete NFS files)
kubectl get pv media-staging-pv -o yaml
kubectl delete pv media-staging-pv

# Verify staging directory is empty on micro-nas, then remove stale export line and reload NFS
ssh gman@192.168.1.250 "du -sh /mnt/export/storage/media-sync/staging && find /mnt/export/storage/media-sync/staging -maxdepth 3 -ls"
ssh gman@192.168.1.250 "sudo sed -i '\|^/mnt/export/storage/media-sync/staging |d' /etc/exports && sudo exportfs -rav && rmdir /mnt/export/storage/media-sync/staging/movies /mnt/export/storage/media-sync/staging"
```

**Why:** Keeps `etcd` and `/etc/exports` drift-free so `preflight_check.sh` and `post_check.sh` can enforce strict 1:1 export parity.

---

### Phase 1: Workstation Pre-Flight Preparation

#### 1.1 Verify SSH Host Keys Out-of-Band
If a node's SSH host key in `~/.ssh/known_hosts` is stale, verify its real `ED25519` fingerprint directly through the Proxmox QEMU Guest Agent before refreshing `known_hosts`:

```bash
# Compare in-guest key fingerprint via Proxmox hypervisor against network ssh-keyscan
ssh root@192.168.1.200 "qm guest exec 210 -- ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
ssh-keyscan -T 5 -t ed25519 192.168.1.210 2>/dev/null | ssh-keygen -lf -

# Once fingerprints match, refresh ~/.ssh/known_hosts
ssh-keygen -R 192.168.1.210
ssh-keyscan -T 5 -t ed25519 192.168.1.210 >> ~/.ssh/known_hosts
```

**Why:** All maintenance scripts use `BatchMode=yes` strict SSH checking. Verifying via `qm guest exec` avoids blind trust while unblocking unattended SSH archival.

#### 1.2 Verify Workstation IP & Packer HTTP Port (`:8688`)
Packer spins up a temporary HTTP server on the workstation (`http_bind_address_ip:8688`) so the Ubuntu installer VM on Proxmox can fetch `/user-data` over the LAN:

```bash
# Check active workstation LAN IP and ensure packer.pkrvars.hcl matches it
ip -4 -br addr
grep -E '^\s*http_bind_address_ip\s*=' terraform/vm_provisioning/packer-k3s/packer.pkrvars.hcl

# If DHCP changed your workstation IP (e.g. to 192.168.1.124), update http_bind_address_ip:
sed -i -E 's/^(\s*http_bind_address_ip\s*=\s*)"[^"]+"/\1"192.168.1.124"/' \
  terraform/vm_provisioning/packer-k3s/packer.pkrvars.hcl
```

**Why:** A stale DHCP address in `packer.pkrvars.hcl` causes Packer to fail with `bind: cannot assign requested address` (or time out for 20 minutes if `firewalld` blocks `:8688`).

#### 1.3 Check Hypervisor Laptop Lid Policy & In-Flight Transfers
```bash
# Confirm closed laptop lid will not suspend mothership across reboot
ssh root@192.168.1.200 "grep -rnE '^[^#].*LidSwitch' /etc/systemd/logind.conf /etc/systemd/logind.conf.d/ 2>/dev/null"

# Confirm no active torrent/rsync transfers are in flight inside media-acquisition-pod
kubectl logs -n media -l app=media-acquisition -c vpn-media-sync --tail=12
```

**Why:** `mothership` runs on physical laptop hardware (Lenovo V14 G4 IRU); confirming `HandleLidSwitch=ignore` guarantees it will not suspend during reboot, and checking `vpn-media-sync` avoids interrupting active media transfers.

#### 1.4 Dry-Run Pipeline & Execute Live Pre-Flight Gate
```bash
# Dry-run mutating scripts into an isolated temp directory to verify command paths
DRY_RUN=1 RUN_DIR=/tmp/maint-dryrun make maintenance-backup
DRY_RUN=1 RUN_DIR=/tmp/maint-dryrun make maintenance-upgrade STAGE=all
DRY_RUN=1 RUN_DIR=/tmp/maint-dryrun make maintenance-postcheck
rm -rf /tmp/maint-dryrun

# Run the live read-only pre-flight audit
make maintenance-preflight
```

**Why:** Captures pre-maintenance versions into `backup/maintenance/latest/baseline.json`, verifies Proxmox pool headroom (`local`, `local-lvm`, `ext-hdd-storage`), validates `ubuntu-26.04.1-live-server-amd64.iso` SHA256, checks Terraform variable rules (`terraform plan -refresh=false`), and writes `.preflight.ok`.

---

### Phase 2: Backups, `vzdump` Rollback Snapshots & Pre-Cleanup

```bash
ASSUME_YES=1 make maintenance-backup
```

**Why & What Happens Under the Hood:**
1. **IaC & Host Configs**: Archives `terraform.tfstate`, `terraform.tfvars`, `packer.pkrvars.hcl`, `~/.kube/config`, `mothership:/etc/pve` + `/etc/network/interfaces`, and `micro-nas:/etc/exports` + `~/.local/state/syncthing` under `backup/maintenance/latest/artifacts/` (`chmod 700`).
2. **Non-NFS VM-Local State**: While core app data lives on `micro-nas` over NFS, four workloads store data on `k3s-worker-01`'s local disk that gets wiped on VM rebuild:
   - `Pi-hole` (`hostPath: /var/data/pihole/config`) → `pihole-hostpath.tar.gz`
   - `Traefik` (`kube-system/traefik` `local-path` PVC with `acme.json` TLS certs) → `traefik-pvc.tar.gz`
   - `Uptime Kuma` (`networking/uptime-kuma-pvc`, briefly scaled `0 → archive → 1` for SQLite WAL safety) → `uptime-kuma-pvc.tar.gz`
   - `Grafana` (`monitoring/promstack-grafana`) → `grafana-pvc.tar.gz`
   - `Monitoring CRDs` (11 `monitoring.coreos.com` & `monitoring.grafana.com` CRDs not bundled in `prometheus-stack.yaml`) → `monitoring-crds.json`
3. **SHA256 Verification**: Generates and verifies `artifacts/manifest.sha256`.
4. **Disk Trim & `vzdump` Snapshots**: Runs `sudo k3s crictl rmi --prune` and `sudo fstrim -av` on both K3s VMs first (reclaiming ~20+ GiB of old cached container layers so `vzdump` doesn't fill `mothership`'s root partition), creates `zstd` snapshot archives of `VM 100`, `VM 210`, and `CT 250` (`keep-last=1`), and verifies `>= 10 GiB` remains free on `mothership` `/`.
5. **Pre-Cleanup**: Prunes `Succeeded`/`Failed` pods and cleans APT caches, then writes `.backup.ok`.

---

### Phase 3A: Upgrade Base Host OS, Proxmox VE & `micro-nas` (`STAGE=host`)

Running `STAGE=host` separately from `STAGE=vms` isolates hypervisor/kernel upgrades from the K3s VM rebuild.

```bash
ASSUME_YES=1 make maintenance-upgrade STAGE=host
```

**Why & What Happens Under the Hood:**
1. Cordons and drains `k3s-worker-01`, then gracefully shuts down guests in order: `VM 210 → VM 100 → CT 250`.
2. Records `mothership`'s pre-reboot `/proc/sys/kernel/random/boot_id`.
3. Upgrades Debian 13 base packages, Proxmox VE meta-packages, and `proxmox-kernel-*` strictly via `apt-get dist-upgrade` (**never `apt upgrade`**, which breaks Proxmox kernel/meta-package transitions per `AGENT.md` §7).
4. Reboots `mothership` and polls `:22` + `:8006` until `/proc/sys/kernel/random/boot_id` changes (guaranteeing the host actually completed rebooting rather than answering SSH mid-shutdown).
5. Starts `CT 250` (`micro-nas`), runs `apt-get dist-upgrade` inside the container, verifies `exportfs -rav` + `:2049`, and restarts/uncordons the existing K3s VMs.

Verify the post-reboot checkpoint before rebuilding VMs:

```bash
ssh root@192.168.1.200 "cat /etc/debian_version; pveversion; uname -r"
ssh gman@192.168.1.250 "lsb_release -ds; uname -r"
SKIP_CLEAN=1 make maintenance-postcheck
```

**Why:** Confirms the new Proxmox VE release, new `proxmox-kernel`, storage pools, `micro-nas` NFS mounts, and existing K3s workloads are 100% healthy before destroying any compute VMs.

---

### Phase 3B: Bake Ubuntu 26.04.1 Golden Template & Rebuild K3s VMs (`STAGE=vms`)

```bash
ASSUME_YES=1 make maintenance-upgrade STAGE=vms
```

**Why & What Happens Under the Hood:**
1. **16 GB Host RAM Protection**: Drains and stops `VM 210` (`10 GiB` RAM) *without destroying its disk yet*, freeing ~11.8 GiB of RAM on `mothership` so Packer's `2 GiB` build VM cannot trigger hypervisor OOM while preserving instant rollback if `make p-build` fails.
2. **Golden Image Bake (`ID 777`)**: Purges old Template `777` and runs `make p-build` (`ubuntu-26.04.1-live-server-amd64.iso`, `cpu_type = "host"`, ephemeral random SHA-512 `PKR_VAR_vm_password_hash` locked post-install via `curtin in-target -- passwd -l`, pre-installed K3s binary, and sanitized `/etc/machine-id`).
3. **Targeted Compute Rebuild**: Runs `make destroy-workers` and `make destroy-manager` (**never** `make destroy-all`, keeping `CT 250` `micro-nas` untouched), verifies `terraform plan` shows zero destructive changes to `micro_nas`, and runs `make t-apply-infra` to clone fresh Ubuntu `26.04.1 LTS` VMs (`100` & `210`).
4. **SSH Keys, Kubeconfig & K10 CA Token Sync**: Refreshes `~/.ssh/known_hosts` for `.185` and `.210`, installs `/etc/rancher/k3s/k3s.yaml` to `~/.kube/config`, and syncs the new control-plane `/var/lib/rancher/k3s/server/node-token` (`K10<NEW-CA-HASH>::server:...`) onto `k3s-worker-01` and local `terraform.tfvars` (a rebuilt control plane generates a fresh cluster CA, invalidating previous `K10` CA prefixes).
5. **Cluster Re-Hydration & Local Volume Restore**:
   - Applies control-plane `NoSchedule` taint and `worker` node role label.
   - Restores `/var/data/pihole/config` (`1000:1000`) onto `k3s-worker-01`.
   - Pre-creates `networking`, `media`, and `monitoring` namespaces and runs `make t-apply-k3s` (secrets & `homepage-config`).
   - Deploys MetalLB (`v0.14.8`) + `make infra-up`, then restores `traefik-pvc.tar.gz` (`acme.json`, `chmod 600`) so Let's Encrypt TLS certs resume immediately.
   - Applies `monitoring-crds.json` (`kubectl apply --server-side --force-conflicts`) and runs `make grafana-up`.
   - Deploys active production apps (`make pihole-up homepage-up vaultwarden-up uptime-kuma-up plex-up media-sync-up jarvis-up`, excluding optional `karakeep`/`navidrome`/`jellyfin`) and restores `uptime-kuma-pvc.tar.gz` preserving `root:root` archive ownership.

#### Resuming Mid-Stage (Troubleshooting Shortcuts)
- **If Packer (`ID 777`) fails or hangs during autoinstall**: Inspect the live VM console directly from Proxmox via QMP monitor:
  ```bash
  ssh root@192.168.1.200 "echo 'screendump /tmp/vm777.ppm' | qm monitor 777"
  ```
- **If Template `777` already succeeded** and you need to re-run from Terraform VM teardown onward:
  ```bash
  SKIP_PACKER_BUILD=1 ASSUME_YES=1 make maintenance-upgrade STAGE=vms
  ```
- **If `VM 100` & `VM 210` are already cloned** and you only need to re-run K3s stack re-hydration:
  ```bash
  SKIP_PACKER_BUILD=1 SKIP_VM_PROVISION=1 ASSUME_YES=1 make maintenance-upgrade STAGE=vms
  ```

---

### Phase 4: Post-Upgrade Cleanup, Troubleshooting & Final Sitrep

```bash
ASSUME_YES=1 make maintenance-postcheck
```

**Why & What Happens Under the Hood:**
1. Prunes `Succeeded`/`Failed` pod records (`helm-install-*` jobs) and runs `apt-get autoremove --purge` on `mothership` (retaining both the running kernel and 1 fallback `proxmox-kernel` for GRUB recovery).
2. Evaluates all **12 health gates**: before/after version parity, node readiness, 100% container readiness (waiting up to 120s for probes to settle), `11/11` Bound PVCs, `micro-nas` `:2049` & 1:1 `/etc/exports`, node memory budgets, MetalLB VIPs (`.240`, `.242`, `.243`), Pi-hole `:53`, all HTTPS Ingress routes via Traefik, Let's Encrypt certificate issuer check, and NordLynx WireGuard `wg0` handshake freshness.
3. Saves the complete before/after report to `backup/maintenance/latest/sitrep.md` and writes `.postcheck.ok`.

#### Known Post-Hydration Edge Cases & Quick Fixes
1. **NordLynx WireGuard (`wg0`) down on cold worker boot**:
   - *Symptom*: `post_check.sh` reports `wg0 interface missing or down in media-acquisition-pod` because `wg-quick up wg0` hit a one-time cold-boot race while kernel `7.0` autoloaded netfilter modules, and upstream `bubuntux/nordlynx` lacks `set -e` in `/etc/services.d/wireguard/run`.
   - *Fix*: Bring `wg0` up inside `nordlynx` (or restart `deployment/media-acquisition-pod`) and verify handshake:
     ```bash
     kubectl exec -n media deploy/media-acquisition-pod -c nordlynx -- wg-quick up wg0
     kubectl exec -n media deploy/media-acquisition-pod -c nordlynx -- wg show wg0
     ```
2. **Uptime Kuma `chown: changing ownership of '/app/data/...': Operation not permitted`**:
   - *Symptom*: `louislam/uptime-kuma:1` runs its entrypoint as `root` with `CAP_CHOWN` dropped (`drop: [ALL]`), so `/app/data` must remain owned by `root:root` (`system_upgrade.sh` now preserves `root:root` automatically).
   - *Fix*:
     ```bash
     KUMA_DIR="$(kubectl get pv "$(kubectl get pvc uptime-kuma-pvc -n networking -o jsonpath='{.spec.volumeName}')" -o jsonpath='{.spec.local.path}')"
     ssh gman@192.168.1.210 "sudo chown -R root:root '${KUMA_DIR}'"
     kubectl rollout restart deployment/uptime-kuma -n networking
     ```

---

## 3. Emergency Rollback Procedures

1. **Proxmox Host Kernel Regression** (run on `root@192.168.1.200`):
   ```bash
   proxmox-boot-tool kernel list
   proxmox-boot-tool kernel pin <previous-kernel-version>
   systemctl reboot
   ```
2. **Full K3s VM Rollback from `vzdump`** (run on `root@192.168.1.200` + workstation):
   ```bash
   # On mothership:
   ls -lt /var/lib/vz/dump/vzdump-qemu-*
   qm stop 100 || true && qm destroy 100 --purge
   qm stop 210 || true && qm destroy 210 --purge
   qmrestore /var/lib/vz/dump/<vzdump-qemu-100-archive>.vma.zst 100 --storage local-lvm
   qmrestore /var/lib/vz/dump/<vzdump-qemu-210-archive>.vma.zst 210 --storage local-lvm
   qm start 100 && sleep 10 && qm start 210

   # On workstation:
   cp backup/maintenance/latest/artifacts/iac/kubeconfig.bak ~/.kube/config
   cp backup/maintenance/latest/artifacts/iac/terraform.tfstate terraform/vm_provisioning/terraform.tfstate
   ```

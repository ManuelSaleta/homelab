packer {
  required_plugins {
    proxmox = {
      version = "~> 1"
      source  = "github.com/hashicorp/proxmox"
    }
  }
}

# --- DECLARE VARIABLES (No defaults, values come from tfvars) ---
variable "proxmox_endpoint" { type = string }
variable "proxmox_api_token" {
  type      = string
  sensitive = true
}
variable "proxmox_api_token_id" { type = string }
variable "proxmox_api_token_secret" {
  type      = string
  sensitive = true
}
variable "proxmox_template_vm_id" { type = string }
variable "proxmox_node_name" { type = string }
variable "http_bind_address_ip" { type = string }
variable "k3s_share_token" {
  type      = string
  sensitive = true
}
variable "ssh_username" {
  type    = string
  default = "gman"
}
variable "ssh_public_key_path" {
  type    = string
  default = "~/.ssh/id_ed25519.pub"
}
variable "vm_password_hash" {
  type      = string
  default   = "!"
  sensitive = true
}

# --- BUILDER CONFIGURATION ---
source "proxmox-iso" "k3s_template" {

  # Proxmox connection details
  proxmox_url              = "${var.proxmox_endpoint}api2/json"
  username                 = var.proxmox_api_token_id
  token                    = var.proxmox_api_token_secret
  node                     = var.proxmox_node_name
  insecure_skip_tls_verify = true

  # Image iso source
  boot_iso {
    type         = "scsi"
    iso_file     = "local:iso/ubuntu-26.04.1-live-server-amd64.iso"
    unmount      = true
    iso_checksum = "none" # Verify against official releases.ubuntu.com/26.04/SHA256SUMS or set to 'none'
  }


  # VM Template details
  vm_name              = "ubuntu-k3s-template"
  vm_id                = var.proxmox_template_vm_id
  template_description = "Packer built - Ubuntu 26.04.1 LTS K3s Base Image"
  tags                 = "k3s;Ubuntu;Template"

  # VM OS and Hardware details
  os              = "l26"  # Linux 2.6/3.x/4.x/5.x/6.x (64-bit)
  cpu_type        = "host" # Expose host x86-64-v3/AES/PCLMUL flags required by Ubuntu 26.04 & workloads
  cores           = 2      # 2 CPU cores
  memory          = 2048   # 2 GB RAM
  scsi_controller = "virtio-scsi-pci"

  disks {
    disk_size    = "20G"
    format       = "raw"
    storage_pool = "local-lvm"
    type         = "scsi"
  }

  network_adapters {
    model  = "virtio"
    bridge = "vmbr0"
  }

  # HTTP Server for Cloud-Init, serving the autoinstall config and SSH keys
  # Packer will spin up a temporary HTTP server on the host machine to serve these files during the VM build process.
  # Using the same min and max port forces it to use a specific port, which we can reference in the autoinstall config.
  http_port_min     = 8688
  http_port_max     = 8688
  http_content = {
    "/meta-data" = ""
    "/user-data" = templatefile("${path.root}/http/user-data", {
      ssh_username     = var.ssh_username
      ssh_public_key   = trimspace(file(pathexpand(var.ssh_public_key_path)))
      vm_password_hash = var.vm_password_hash
    })
  }
  http_bind_address = var.http_bind_address_ip # This should be the IP of the machine running Packer, reachable by the Proxmox host and the VM during build.

  # Boot command sequence to automate the installation process using the autoinstall config served by the HTTP server.
  # This sequence sends keystrokes to the VM console to select the appropriate boot options and point to the autoinstall config. The {{ .HTTPIP }} and {{ .HTTPPort }} placeholders are dynamically replaced by Packer with the actual IP and port of the HTTP server.
  # The autoinstall config will be served from http://<packer_host_ip>:8688/user-data during the build, and the boot command tells the installer to fetch it from there.
  # Extremely time, and syntactically sensitive. BE CAREFUL TOUCHING THIS.
  boot_wait = "6s"
  boot_command = [
    "<up><wait>",
    "c<wait3>",
    "linux /casper/vmlinuz autoinstall <wait>",
    "\"ds=nocloud;s=http://{{ .HTTPIP }}:{{ .HTTPPort }}/\" <wait>",
    "---<enter><wait5>",
    "initrd /casper/initrd<enter><wait8>",
    "boot<enter>"
  ]

  #TODO: document QEMU Instructs Proxmox to provision a virtual QEMU Guest Agent interface channel
  qemu_agent   = true
  communicator = "ssh"
  ssh_username = var.ssh_username
  ssh_timeout  = "20m"

  # Point Packer directly to the local private key file on the Fedora workstation
  ssh_private_key_file = "~/.ssh/id_ed25519"
}

build {
  sources = ["source.proxmox-iso.k3s_template"]

  provisioner "shell" {
    inline = [
      "echo 'Downloading K3s installer...'",
      "curl -sfL https://get.k3s.io -o install.sh",
      "chmod +x install.sh",
      "sudo INSTALL_K3S_SKIP_ENABLE=true INSTALL_K3S_SKIP_START=true ./install.sh"
    ]
  }

provisioner "shell" {
    inline = [
      "echo 'Cleaning up system state...'",
      "sudo cloud-init clean",
      "sudo truncate -s 0 /etc/machine-id",
      "sudo rm -f /var/lib/dbus/machine-id",
      "sudo ln -s /etc/machine-id /var/lib/dbus/machine-id",
      "sudo apt-get clean",
      "rm -f ~/.bash_history"
    ]
  }
}

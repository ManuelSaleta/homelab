# ==============================================================================
# Purpose: Dynamically provision Kubernetes primitives from Terraform Variables
# Prevents raw sensitive secret tokens from being tracked in plain text git YAML files.
# ==============================================================================

#1. Vaultwarden password manager token
resource "kubernetes_secret_v1" "vaultwarden_secret" {
  metadata {
    name      = "vaultwarden-secret"
    namespace = "networking"
  }

  type = "Opaque"

  data = {
    ADMIN_TOKEN = var.vaultwarden_admin_token
  }
}

# 1. Tailscale Subnet/Mesh Network Secret
resource "kubernetes_secret_v1" "tailscale_secret" {
  metadata {
    name      = "tailscale-secret"
    namespace = "networking"
  }

  type = "Opaque"

  data = {
    TS_AUTH_KEY         = var.tailscale_auth_key
    TS_API_TOKEN        = var.tailscale_api_token
    TS_NAS_DEVICE_ID    = var.tailscale_device_id_nas
    TS_LAPTOP_DEVICE_ID = var.tailscale_device_id_mac
  }
}

# 1. TRAEFIK DNS-01 CHALLENGE SECRET (kube-system namespace)
resource "kubernetes_secret_v1" "traefik_cloudflare_api_token" {
  metadata {
    name      = "cloudflare-dns-api-token"
    namespace = "kube-system"
  }

  type = "Opaque"

  data = {
    # Traefik expects the literal string 'CF_API_TOKEN' as its environment variable key
    CF_API_TOKEN = var.cloudflare_dns_api_token
  }
}

# 2. CLOUDFLARE TUNNEL EDGE INGRESS SECRET
resource "kubernetes_secret_v1" "cloudflare_tunnel_secret" {
  metadata {
    name      = "cloudflare-tunnel-secret"
    namespace = "networking"
  }

  type = "Opaque"

  data = {
    # 🎯 Pulls the cloudflared tunnel credentials JSON or token from tfvars
    CF_TUNNEL_TOKEN = var.cloudflare_tunnel_token
    CF_API_TOKEN    = var.cloudflare_api_token
    CF_TUNNEL_ID    = var.cloudflare_tunnel_id
    CF_ACCOUNT_ID   = var.cloudflare_account_id
  }
}

# 2. Core Infrastructure Secrets (e.g., Pi-hole Admin Access)
resource "kubernetes_secret_v1" "pihole_secret" {
  metadata {
    name      = "pihole-secret"
    namespace = "networking" # Matches the Homepage dashboard deployment namespace
  }

  type = "Opaque"

  data = {
    # 🎯 Pulls the "<admin-homelab-pass>" securely out of plain-text YAML
    PIHOLE_PASSWORD = var.pihole_admin_password
    PIHOLE_API_KEY  = var.pihole_api_key
  }
}

# 2. Core Infrastructure Secrets (e.g., Proxmox Homepage Widget Access)
resource "kubernetes_secret_v1" "proxmox_secret" {
  metadata {
    name      = "proxmox-secret"
    namespace = "networking" # Matches the Homepage dashboard deployment namespace
  }

  type = "Opaque"

  data = {
    # 🎯 Pulls the "<admin-homelab-pass>" securely out of plain-text YAML
    PROXMOX_WIDGET_USER     = var.proxmox_widget_user
    PROXMOX_WIDGET_PASSWORD = var.proxmox_vm_auditor_password
    PROXMOX_URL             = var.proxmox_endpoint
    PROXMOX_NODE_NAME       = var.proxmox_node_name
    PROXMOX_USER            = var.proxmox_api_user
    PROXMOX_TOKEN_ID        = var.proxmox_api_token_id # e.g., "root@pam!homepage"
    PROXMOX_TOKEN_SECRET    = var.proxmox_api_token_secret
  }
}

resource "kubernetes_secret_v1" "grafana-secret" {
  metadata {
    name      = "grafana-secret"
    namespace = "networking" # Enables Homepage Grafana Widget, thus belongs to the networking namespace
  }

  type = "Opaque"

  data = {
    GRAFANA_API_KEY  = var.grafana_api_key
    GRAFANA_USERNAME = var.grafana_username
    GRAFANA_PASSWORD = var.grafana_password
  }
}

resource "kubernetes_secret_v1" "homepage_media_secret" {
  metadata {
    name      = "homepage-media-secret"
    namespace = "networking" # Enables Homepage Media Widgets (Radarr, Prowlarr, qBittorrent, Plex) in networking namespace
  }

  type = "Opaque"

  data = {
    RADARR_API_KEY   = var.radarr_api_key
    PROWLARR_API_KEY = var.prowlarr_api_key
    QBIT_PASSWORD    = var.qbit_password
    PLEX_TOKEN       = var.plex_token
  }
}

resource "kubernetes_secret_v1" "promstack_grafana_secret" {
  metadata {
    name      = "promstack-grafana"
    namespace = "monitoring"
  }

  type = "Opaque"

  data = {
    "admin-user"     = var.grafana_username
    "admin-password" = var.grafana_password
    "ldap-toml"      = ""
  }
}

# The background image asset
resource "kubernetes_secret_v1" "homepage_background" {
  metadata {
    name      = "homepage-background"
    namespace = "networking"
  }

  binary_data = {
    # Reads the raw image from your local directory and encodes it to base64 automatically
    "homepage_background.webp" = filebase64("${path.module}/../../kubernetes/applications/homepage/config/assets/homepage_background.webp")
  }
}

resource "kubernetes_secret_v1" "karakeep_secret" {
  metadata {
    name      = "karakeep-secret"
    namespace = "networking"
  }

  type = "Opaque"

  data = {
    NEXTAUTH_SECRET  = var.karakeep_nextauth_secret
    MEILI_MASTER_KEY = var.karakeep_meili_master_key
  }
}

resource "kubernetes_secret_v1" "plex_secret" {
  metadata {
    name      = "plex-secret"
    namespace = "media"
  }

  type = "Opaque"

  data = {
    PLEX_CLAIM = var.plex_claim_token
  }
}

resource "kubernetes_secret_v1" "media_sync_secrets" {
  metadata {
    name      = "media-sync-secrets"
    namespace = "media"
  }

  type = "Opaque"

  data = {
    "nordlynx-private-key"       = var.nordlynx_private_key
    "prowlarr-api-key"           = var.prowlarr_api_key
    "radarr-api-key"             = var.radarr_api_key
    "qbit-password"              = var.qbit_password
    "plex-token"                 = var.plex_token
    "webhook-secret-token"       = var.jarvis_webhook_secret_token
    "slack-bot-token"            = var.jarvis_slack_bot_token
    "slack-webhook-url"          = var.slack_webhook_url
    "slack-notification-channel" = length(trimspace(var.slack_notification_channel)) > 0 ? var.slack_notification_channel : (length(trimspace(var.jarvis_slack_activity_channel)) > 0 ? var.jarvis_slack_activity_channel : var.jarvis_slack_alerts_channel)
  }
}

resource "kubernetes_secret_v1" "media_sync_ssh_secret" {
  metadata {
    name      = "media-sync-ssh-secret"
    namespace = "media"
  }

  type = "Opaque"

  data = {
    "id_ed25519_mediasync" = fileexists(pathexpand(var.mediasync_ssh_private_key_path)) ? file(pathexpand(var.mediasync_ssh_private_key_path)) : ""
  }
}

resource "kubernetes_secret_v1" "jarvis_secrets" {
  metadata {
    name      = "jarvis-secrets"
    namespace = "monitoring"
  }

  type = "Opaque"

  data = {
    "slack-bot-token"        = var.jarvis_slack_bot_token
    "slack-app-token"        = var.jarvis_slack_app_token
    "user-whitelist"         = var.jarvis_user_whitelist
    "slack-alerts-channel"   = var.jarvis_slack_alerts_channel
    "slack-activity-channel" = length(trimspace(var.jarvis_slack_activity_channel)) > 0 ? var.jarvis_slack_activity_channel : var.jarvis_slack_alerts_channel
    "grafana-token"          = var.grafana_api_key
    "webhook-secret-token"   = var.jarvis_webhook_secret_token
    "plex-token"             = var.plex_token
    "gemini-api-key"         = var.jarvis_gemini_api_key
  }
}


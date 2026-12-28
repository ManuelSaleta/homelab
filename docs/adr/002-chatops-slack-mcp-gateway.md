# ADR 002: Zero-Trust Slack ChatOps Gateway & Antigravity MCP Server Integration

- **Status:** Accepted
- **Date:** 2026-11-11 (Updated 2026-12-18 for in-cluster `Jarvis.Sharp` MCP Server & Grafana HITL Harness)
- **Related Issues:** [#39](https://github.com/ManuelSaleta/homelab/issues/39), [#42](https://github.com/ManuelSaleta/homelab/issues/42), [#80](https://github.com/ManuelSaleta/homelab/issues/80), [#87](https://github.com/ManuelSaleta/homelab/issues/87)

---

## 1. Context & Problem Statement

Homelab services such as `vpn-media-sync` (`Sync.Sharp`) and `promstack-grafana` require a secure mechanism to push interactive notifications (e.g., top-10 trending media candidate batches or cluster alert notifications) to the operator and receive inbound commands or approvals (e.g., `/download 1 3 6 10` or `[🔄 Restart Deployment]`) **without** exposing internal homelab endpoints or opening inbound router ports to the public internet.

Additionally, rather than building a single-purpose webhook relay, the homelab benefits from an intelligent, autonomous ChatOps co-pilot powered by the **Antigravity CLI (`agy`)** and the **Model Context Protocol (MCP)**, while respecting the severe memory constraints of the 16 GB Proxmox host (`mothership`).

---

## 2. Architecture Overview: Decoupled Ingress & Egress

In the MCP architecture, the AI agent acts as the **MCP Client** while homelab subsystems act as **MCP Servers**. Full two-way communication separates **Zero-Trust Inbound Ingress** from **Outbound Tool Execution**:

```mermaid
flowchart TD
    Slack["Slack API (Cloud)"]
    Gateway["Slack ChatOps Gateway Daemon<br/>(Fedora Workstation Proxy)<br/>• Outbound Socket Mode (WSS)<br/>• Enforces USER_WHITELIST & Rate Limits<br/>• 24h TTL Candidate Batch Store"]
    Agent["Antigravity CLI Agent (agy)<br/>• google-antigravity SDK / agy acp<br/>• Multi-step reasoning & guardrails"]
    SlackMCP["Slack MCP Server<br/>(@modelcontextprotocol/server-slack)"]
    HomelabMCP["Homelab Remediator MCP Server<br/>(services/chatops/mcp/server.py)<br/>• query_plex_library (#42)<br/>• trigger_media_sync_download (#39)<br/>• k8s_get_pod_diagnostics<br/>• k8s_restart_deployment<br/>• ssh_node_health_check"]

    Slack <-->|"Outbound WSS (Socket Mode)<br/>Zero Open Router Ports"| Gateway
    Gateway -->|"Inbound Commands & Alerts"| Agent
    Agent -->|"Stdio / Streamable HTTP"| SlackMCP
    Agent -->|"Stdio / Streamable HTTP"| HomelabMCP
    SlackMCP -->|"Thread Replies & Reactions"| Slack
```

---

## 3. Key Architecture Decisions

### 3.1 Zero-Trust Inbound Communication: Slack Socket Mode

| Option | Inbound Ports Required | Public DNS / Tunnel Required | Assessment |
| :--- | :--- | :--- | :--- |
| **Slack Socket Mode (Selected)** | **0** (Outbound `wss://wss-primary.slack.com`) | None | Rich Block Kit interactivity, native thread model for alert triage, and official `@modelcontextprotocol/server-slack` ecosystem support. |
| **Discord Gateway (WebSocket)** | **0** (Outbound WSS) | None | Viable zero-port alternative, but lacks native MCP server parity with the existing Slack setup. |
| **Cloudflare Tunnel + Webhook** | 0 router ports, but exposes public HTTPS ingress route | Yes (`cloudflared` + public hostname + HMAC verification) | Rejected to eliminate public ingress surface area altogether. |

### 3.2 Authorization, Rate Limiting & Inter-Service Authentication

1. **Fail-Closed User Whitelist (`USER_WHITELIST`)**:
   - Every inbound Slack slash command (`/download`, `/agy`), `@Antigravity` mention, and interactive Block Kit button action checks the caller's Slack `user_id` against `USER_WHITELIST`.
   - If `USER_WHITELIST` is unset or the `user_id` is not explicitly listed, the gateway rejects the request immediately and logs an audit warning.
2. **Sliding-Window Rate Limiting & Input Sanitization**:
   - Per-user sliding window limiter prevents accidental command floods.
   - All Kubernetes namespace/resource identifiers and node IP addresses passed to MCP tools are validated against strict regex patterns (`^[a-z0-9]([-a-z0-9]*[a-z0-9])?$`) and an explicit node IP allowlist (`192.168.1.180`, `192.168.1.210`, `192.168.1.211`, `192.168.1.50`).
3. **Mutual Secret Webhook Dispatch (`WEBHOOK_SECRET_TOKEN`)**:
   - When the gateway or MCP server dispatches approved media selections to `media-sync`, it includes both `X-Webhook-Secret: <WEBHOOK_SECRET_TOKEN>` and an HMAC-SHA256 payload signature (`X-Signature-SHA256: sha256=<digest>`).

### 3.3 State Management & Interactive UX (`media-sync` Candidate Approval)

- **24-Hour TTL Candidate Batch Store**:
  - `CandidateStateStore` maps 1-based display indices (`[1]..[10]`) to candidate metadata (`imdb_id`, `title`, `year`, `media_type`, `magnet_or_info_hash`).
  - Batches automatically expire after `CANDIDATE_BATCH_TTL_SECONDS` (default `86400` seconds / 24 hours) and are persisted to disk (`~/.local/share/homelab-chatops/candidate_state.json`) so daemon restarts do not lose active selections.
- **Dual Interaction Modes**:
  1. **CLI Slash Command**: `/download 1 3 6 10` (or `/download 1,3,6,10`).
  2. **Interactive Slack Block Kit UI**: Individual candidate approval buttons (`Download #1`, etc.) and batch action buttons rendered directly in the notification message.

### 3.4 Hosting Model: Fedora Workstation as Operational Proxy

| Dimension | Option 1: In-Cluster K3s Pod | Option 2: Fedora Workstation Proxy (Selected) |
| :--- | :--- | :--- |
| **K3s & SSH Access** | Requires mounting cluster-admin `ServiceAccount` & SSH private keys into cluster secrets | Uses existing authenticated `~/.kube/config` and `~/.ssh/` keys on workstation |
| **Antigravity CLI Auth** | Requires extracting and rotating session tokens inside a container | Uses existing authenticated `agy` CLI installation natively |
| **Cluster Memory Impact** | Consumes worker RAM on memory-constrained 16 GB `mothership` host | **Zero K3s cluster overhead**; runs as a lightweight `systemd --user` service |
| **Network Ingress** | Outbound Socket Mode WSS | Outbound Socket Mode WSS |

### 3.5 Standardized Outbound Slack Notifications: `Simple.Sdk`

- All `.NET 10` homelab workloads (such as `vpn-media-sync` powered by `Sync.Sharp` `0.0.2+`) standardize outbound Slack notifications on [`Simple.Sdk`](https://www.nuget.org/packages/Simple.Sdk/) (`IClientProvider<SlackClient>`) rather than hand-written webhook `HttpClient` callers.
- Container and Kubernetes deployments bind `SLACK_BOT_TOKEN`, `SLACK_WEBHOOK_URL`, and `SLACK_NOTIFICATION_CHANNEL` from `media-sync-secrets` (`secrets.tf`), relying on `Simple.Sdk`'s built-in graceful no-op when unconfigured and warning-only failure isolation so transient Slack outages never interrupt media acquisition or transfers.

---

## 4. Grafana Alert Ingestion, MCP Triage & HITL Approval Workflow

1. **Declarative Webhook Delivery**: `promstack-grafana` (`monitoring` namespace) provisions `grafana-alerting-contact-points` to deliver structured Unified Alerting payloads (`firing` and `resolved`) directly over cluster-local HTTP (`POST http://jarvis-sharp-service.monitoring.svc.cluster.local:8080/api/v1/alerts/grafana`, authenticated via `Authorization: Bearer ${JARVIS_WEBHOOK_SECRET}`).
2. **Read-Only MCP Diagnostic Triage**: `Jarvis.Sharp`'s embedded MCP-client triage harness connects to its local `ModelContextProtocol` server (`/mcp`), filtering strictly to read-only diagnostic tools (`query_loki_logs`, `get_pod_diagnostics`, `list_namespace_events`, `get_workload_status`, `query_plex_library`, `read_slack_thread`) to synthesize a root-cause analysis and candidate remediation actions.
3. **Stateful `#homelab-alerts` Proposal (`Simple.Sdk`)**: `Jarvis.Sharp` persists the incident in `IncidentStateStore` (`PendingApproval`) and posts a dynamic Block Kit proposal card to `#homelab-alerts` (`SLACK_ALERTS_CHANNEL`) via `Simple.Sdk` (`IClientProvider<SlackClient>.PostAsync`):
   - `[✅ Approve: <Proposed Action>]` (`hitl_approve_action`)
   - `[📜 Diagnostic Trace]` (`hitl_view_trace`)
   - `[❌ Reject / Dismiss]` (`hitl_reject_proposal`)
4. **Human-in-the-Loop (HITL) Execution & Thread Refinement**: Jarvis waits for whitelisted admin input (`USER_WHITELIST`). Admins may reply `@jarvis` in the incident thread to refine the diagnosis/proposal or click `[✅ Approve]`, which atomically claims the incident (`PendingApproval` → `Executing`), invokes the approved mutating MCP tool (`restart_deployment` / `trigger_media_sync`), updates the proposal card in-place via `Simple.Sdk` (`UpdateAsync`), and records the outcome in-thread. If Grafana sends a `resolved` webhook first, pending proposals auto-close in-place.

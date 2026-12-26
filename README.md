# cloud-ai-browser

A provider-swappable cloud VM sandbox for running a persistent, authenticated browser driven by **Google Antigravity**—accessible privately over **Tailscale** with zero public ports exposed.

## Why This Exists

Running an AI-driven browser on your personal laptop mixes agent sessions with your daily profile, files, and local network. Moving the browser and Antigravity into a dedicated cloud sandbox gives you strong isolation—while keeping your setup codified in Git so you can move between **GCP**, **Fly.io**, or any Ubuntu 24.04 host (Vultr, DigitalOcean, Hetzner, AWS, or a home mini PC) in minutes.

## Architecture

```text
Your Laptop / Phone
  ├── Antigravity Web / Mobile (Remote Control) or Antigravity App (SSH)
  └── Browser ──► Tailscale HTTPS (https://<host>.<tailnet>.ts.net) ──► noVNC (:6080)
                                                                            │
┌───────────────────────────────────────────────────────────────────────────▼──┐
│ Cloud Sandbox (GCP Compute Engine  OR  Fly.io Machine  OR  Any Ubuntu VM)    │
│                                                                              │
│  ┌──────────────────────┐   ┌─────────────────────────────────────────────┐  │
│  │ Tailscale            │   │ Lightweight Desktop (:1 via Xvfb + Openbox) │  │
│  │ • Zero public ports  │   │ • Antigravity App (built-in browser)        │  │
│  │ • Tailscale SSH      │   │ • Google Chrome (for `agy` / `/browser`)    │  │
│  │ • Optional Exit Node │   │ • x11vnc + noVNC bound only to 127.0.0.1    │  │
│  └──────────────────────┘   └─────────────────────────────────────────────┘  │
│                                                                              │
│  Persistent Volume (/data): browser profiles, Antigravity state, Tailscale   │
└──────────────────────────────────────────────┬───────────────────────────────┘
                                               │ (optional `just backup` / `restore`)
                                               ▼
                               Encrypted `restic` backups (Cloudflare R2 / S3 / B2)
```

### Design Principles for Easy Provider Swapping

1. **95% shared runtime, 5% cloud wrapper:** Everything inside [`provision/`](provision/) runs identically on GCP, Fly.io, and any stock Ubuntu 24.04 VM.
2. **Zero cloud-specific networking:** Tailscale handles SSH, HTTPS access to the desktop (`tailscale serve`), and stable MagicDNS naming—no public IPs, open firewalls, or DNS updates when swapping clouds.
3. **Optional home IP egress:** Many websites challenge datacenter IPs. Setting `TS_EXIT_NODE` routes outbound browser traffic through a Tailscale exit node (e.g., an Apple TV, Android TV, or Raspberry Pi at home) while keeping all browser/agent execution sandboxed in the cloud.
4. **Cloud-agnostic encrypted state:** [`scripts/backup-state.sh`](scripts/backup-state.sh) and [`scripts/restore-state.sh`](scripts/restore-state.sh) snapshot `/data` with `restic` to any S3-compatible bucket (Cloudflare R2, Backblaze B2, AWS S3) so your profiles survive provider swaps.

---

## Two Supported Antigravity Browser Modes

Both the **Antigravity App** and **Antigravity CLI (`agy`)** are installed on the sandbox:

| Mode | How it works | Best for |
| :--- | :--- | :--- |
| **Antigravity App + Built-in Browser** *(Recommended)* | Open the sandbox desktop via noVNC, launch `antigravity-app`, sign in, and turn on **Settings → Environments → Remote Control**. Log into your sites in the App's built-in browser once. | Persistent isolated cookies, no Chrome remote-debugging prompts, live takeover from Antigravity Mobile. |
| **Antigravity CLI (`agy`) + Chrome `/browser`** | Run `agy remote-control start --name cloud-ai-browser` (or connect from your laptop's Antigravity App via **Connect over SSH**). Enable `chrome://inspect/#remote-debugging` in Chrome on the desktop. | Explicit `/browser` workflows, DevTools profiling/traces, or SSH-first workflows. |

---

## Prerequisites

* A [Tailscale](https://tailscale.com) account + a **reusable auth key** (`TS_AUTHKEY`) from the Tailscale admin console.
  * Enable **HTTPS Certificates** and **MagicDNS** in Tailscale DNS settings so `tailscale serve` works out of the box.
* [`just`](https://github.com/casey/just) (recommended; or run the underlying commands directly).
* For **GCP**: [`tofu`](https://opentofu.org) (or `terraform`) and `gcloud` CLI authenticated (`gcloud auth application-default login`).
* For **Fly.io**: [`flyctl`](https://fly.io/docs/flyctl/install/) authenticated (`fly auth login`).

---

## Quickstart

### 1. Configure Environment

```bash
cp .env.example .env
# Edit .env with your TS_AUTHKEY, chosen hostname, and provider settings
```

### 2A. Deploy on GCP Compute Engine (supports stop/start to pay pennies when idle)

```bash
cp providers/gcp/terraform.tfvars.example providers/gcp/terraform.tfvars
# Fill in gcp_project_id (and optional machine_type / region)

just up gcp
```

Wait ~2–3 minutes for `cloud-init` to finish installing the runtime, then check status:

```bash
just ssh                  # Connects over Tailscale SSH (zero public SSH port)
just logs-bootstrap       # Tail cloud-init progress on first boot
```

Save money when not using it (keeps your persistent `/data` disk intact):

```bash
just stop gcp
just start gcp
```

### 2B. Deploy on Fly.io (persistent Machine + Volume, zero public ports)

```bash
just up fly
```

Stop/start the Fly Machine anytime (volume at `/data` persists across stops):

```bash
just stop fly
just start fly
```

---

## First-Time Sign-In (Desktop Access)

1. Open the private desktop URL (only reachable from devices on your Tailnet):
   ```bash
   just open
   # Opens https://<TS_HOSTNAME>.<your-tailnet>.ts.net/vnc.html?autoconnect=1&resize=remote
   ```
2. On the desktop, right-click anywhere to open the menu (or run from a terminal):
   * **Option 1 (Antigravity App):** Launch **Antigravity App**, sign in, enable **Settings → Environments → Remote Control**, and log into any sites you want inside its built-in browser.
   * **Option 2 (`agy` CLI + `/browser`):** Launch **Google Chrome**, open `chrome://inspect/#remote-debugging`, enable **Allow remote debugging for this browser instance**, and log into your sites. Then run `agy` over `just ssh` and enable `agy remote-control start --name cloud-ai-browser`.
3. Lock down **Browser Actuation Rules** (allowlist only the domains you want the agent to visit—see [`config/antigravity/README.md`](config/antigravity/README.md)).

---

## Swapping Cloud Providers

Because state is decoupled from compute and networking uses Tailscale, migrating from GCP to Fly.io (or any other host) takes four commands:

```bash
# 1. Snapshot /data (browser profiles & Antigravity config) to your encrypted R2/S3/B2 bucket
just backup

# 2. Tear down the old provider
just destroy gcp

# 3. Bring up the new provider
just up fly

# 4. Restore your encrypted state onto the new machine
just restore
```

### Adding Another Cloud Provider (Vultr, DigitalOcean, Hetzner, AWS, or Home Box)

* **Cloud VM:** Create a ~35-line OpenTofu module under `providers/<name>/` that spawns an Ubuntu 24.04 VM (2+ vCPU, 4+ GB RAM), blocks inbound public ports, and passes [`providers/shared/cloud-init.yaml.tftpl`](providers/shared/cloud-init.yaml.tftpl) as user-data.
* **Existing Linux box / home mini PC:** Clone this repo on Ubuntu 24.04 and run:
  ```bash
  sudo ./provision/install-runtime.sh
  sudo TS_AUTHKEY="tskey-auth-..." TS_HOSTNAME="cloud-ai-browser" ./provision/configure-tailscale.sh
  ```

---

## Security Notes

* **Zero public ports:** Both GCP (explicit deny-ingress firewall rule) and Fly.io (no `[http_service]` / `[[services]]`) refuse public inbound connections. Access is exclusively through Tailscale.
* **No secrets in Git:** `.env`, `terraform.tfvars`, and state files are gitignored. Never commit `TS_AUTHKEY`, `RESTIC_PASSWORD`, or browser profiles.
* **Prompt-injection defense:** Always configure Antigravity's Browser Actuation Rules to allowlist only trusted sites, and treat this sandbox as untrusted relative to your personal laptop.
* **Linux keyring note for profile portability:** By default Chrome encrypts cookies using a local keyring tied to the machine. If you want Chrome cookies to restore cleanly across providers without re-signing in, you can set `CHROME_PASSWORD_STORE=basic` in `.env` (only advisable because this VM is a dedicated single-purpose sandbox and `restic` backups are encrypted at rest).

## License

MIT

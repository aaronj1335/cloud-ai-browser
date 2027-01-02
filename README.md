# cloud-ai-browser

A dedicated, hardened **Google Cloud (GCP Compute Engine)** VM sandbox for running long-running, autonomous browser sessions driven by **Google Antigravity**—with **zero public inbound ports**, **zero VPN or network-stack changes** on your laptop or phone, and OS/network containment around the untrusted browser runtime.

## Why This Exists

Running an AI-driven browser autonomously on your personal laptop mixes agent sessions with your daily browser profile, SSH keys, local services, and private network. Moving the browser and Antigravity into an isolated GCP VM gives you:

- **Day-to-day control from any device (laptop or phone):** Use **Antigravity Web** (`antigravity.google.com`) or **Antigravity Mobile** (Android / iOS) via **Remote Control**—including live browser streaming and takeover—over Antigravity's outbound encrypted connection.
- **Zero client VPN or network modifications:** Initial setup and occasional maintenance use **GCP Identity-Aware Proxy (IAP)** and **GCP OS Login** through `gcloud compute ssh --tunnel-through-iap`, which runs inside a single terminal process and disappears when closed.
- **Defense-in-depth outside the agent:** Dedicated isolated VPC, egress port/private-IP firewall, root-owned `nftables` blocking GCP metadata (`169.254.0.0/16`) and forcing `sandbox` web egress through an isolated **OAuth Token-Vault Forward Proxy** (`agy-vault` UID), local root-owned `dnsmasq` with DNS-rebinding protection and query audit logs, unprivileged `sandbox` runtime user with zero `sudo`, on-demand authenticated native VNC, and native GCP Persistent Disk snapshots (zero backup credentials on the VM).
- **Low idle cost:** Pause the VM with `just stop` when you're not using it (your persistent `/data` disk and regional snapshots stay intact for ~$4–5/month).

---

## Intentional Design Constraints: Autonomous Turbo Mode & JavaScript Execution

> **Context for future contributors & AI coding threads:** This project intentionally runs Antigravity in **Turbo mode** (`agentControls.permissionPreset = "turbo"`) with **JavaScript execution enabled** (`browserControls.javascriptExecutionPolicy = "not_enforced"`) and **open-internet browsing allowed** (`BROWSER_STRICT_ALLOWLIST = "false"` by default).

Why these constraints exist:

- **Long-running autonomous browsing sessions:** The agent must be able to navigate across the open web, run in-page JavaScript, and execute multi-step workflows autonomously without stalling on interactive approval prompts.
- **Do not "harden" this repo by forcing `request_review`, disabling JavaScript, or blocking open HTTPS egress by default**—those changes break the core autonomous browsing requirement. (Users who want stricter prompts can still override `ANTIGRAVITY_PERMISSION_PRESET`, `BROWSER_JS_EXECUTION_POLICY`, and `BROWSER_STRICT_ALLOWLIST` in `.env`.)

### What That Means for the Threat Model

Because **Turbo mode** disables Antigravity's in-app Terminal Sandbox and auto-approves commands/files/URLs—and **JavaScript execution** lets the agent inspect/run scripts in visited pages—**treat everything inside the `sandbox` Linux user's blast radius as untrusted during autonomous runs**:

1. **Do not rely on in-app approval prompts or `sandbox`-writable files (`~/.gemini/...`) as a hard security boundary.**
2. **Enforce real boundaries outside the `sandbox` UID (at the OS, kernel, VPC, and laptop layers):**
   - `sandbox` has **zero `sudo` privileges**, locked password, and `DenyUsers sandbox agy-vault` in `sshd`; all admin work runs via GCP OS Login IAM identities.
   - **Isolated OAuth Token-Vault Forward Proxy (`agy-vault` UID, `ENABLE_TOKEN_VAULT="true"` by default):** Runs as a separate, strictly sandboxed Linux user (`agy-vault`) holding `/data/token-vault` (`0700 agy-vault:agy-vault`, also hidden from `sandbox` systemd units via `InaccessiblePaths`). `nftables` enforces fail-closed egress so `sandbox` cannot bypass `127.0.0.1:8888` to talk directly to Google OAuth or the internet. The proxy selectively intercepts only `oauth2.googleapis.com` and allowlisted Antigravity endpoints (passing all general web-browsing TLS traffic through untouched via raw TCP `CONNECT`), stores your real Google `access_token` and `refresh_token` in `/data/token-vault/tokens.json`, hands `sandbox` worthless opaque placeholders (`ya29.agyvault_*` / `1//agyvault_*`), and injects the real token **only** on allowlisted Antigravity API hosts/paths (never `compute.googleapis.com`, `storage.googleapis.com`, `secretmanager.googleapis.com`, `www.googleapis.com/storage/*`, or arbitrary websites). This prevents off-box token exfiltration **and** neutralizes the `cloud-platform` OAuth scope blast radius even under full Turbo mode.
   - Root-owned systemd units (`ProtectSystem=strict`, `ProtectProc=invisible`, `InaccessiblePaths=-/data/token-vault`, `UMask=0077`, memory/task caps), root-owned `/etc/antigravity/admin_settings.json` (pinning `proxy.address` + `caCertPath`, marketplace plugins disabled, `remoteAgentsEnabled: false`), and root-owned Chrome Enterprise policies (`DnsOverHttpsMode: "off"`, `ProxyMode: "fixed_servers"`, `QuicAllowed: false`, no extensions/sync/password manager, metadata/`file://` blocked) cannot be modified by `sandbox`.
   - Dedicated isolated VPC + GCP egress firewall + root-owned `nftables` + local `dnsmasq` (`stop-dns-rebind`, NXDOMAIN blocklist, tamper-proof journald query audit log) block VPC lateral movement, GCP Metadata (`169.254.0.0/16` / `fd20:ce::254`), raw external DNS, SMTP, outbound SSH, and DNS rebinding while keeping open HTTPS/HTTP browsing and Antigravity Remote Control WebRTC working.
   - Zero GCP service account is attached to the VM (no GCP IAM tokens exist to steal).
   - No 24/7 VNC/noVNC listener; `just open` launches an ephemeral, password-authenticated, single-client native VNC session blocked from `sandbox` by `nftables`, keeping your laptop's personal browser completely out of the trust boundary.
   - Backups use regional **GCP Persistent Disk snapshots** orchestrated from your laptop—zero backup credentials ever touch the VM.
3. **Residual risk & credential hygiene (the "Lethal Trifecta"):**
   - Any AI agent with *(a) authenticated browser sessions*, *(b) untrusted open-internet content*, and *(c) autonomous JS/shell + open egress* can be prompt-injected to exfiltrate **browser cookies or workspace files** readable by `sandbox`—and while the VM is running, a compromised process inside `sandbox` can still use the local Token-Vault proxy as a **live inference oracle** against the allowlisted Antigravity endpoints until you run `just stop` or `just restore`. What it **cannot** do is steal a reusable Google OAuth token off the VM or invoke non-Antigravity GCP APIs.
   - **Never sign the sandbox browser into high-value accounts** (primary Gmail, Drive, GCP Console, password manager, banking, or broad-org admin accounts). Note that signing into the **Antigravity App** for Remote Control does *not* automatically sign Chrome or the built-in browser into Gmail/Drive unless you explicitly log in inside a browser tab.
   - Take a clean golden snapshot right after initial setup (`just backup golden`) so you can cleanly roll `/data` back anytime (`just restore`).

---

## Architecture

```text
Your Phone / Laptop (Day-to-Day — No VPN, No CLI Needed)
  └── Antigravity Mobile / Web ──► Encrypted Remote Control (HTTPS + WebRTC) ──┐
                                                                               │
Your Laptop (Initial Setup / Maintenance Only)                                 │
  ├── Native VNC Client (vnc://127.0.0.1:5901, one-time password)              │
  │     └── `just open` (OS Login + IAP SSH -> ephemeral x11vnc, killed on ^C) │
  └── `just backup` / `restore` (GCP API PD Snapshots — zero secrets on VM)    │
        │                                                                      │
┌───────▼──────────────────────────────────────────────────────────────────────▼┐
│ Dedicated Isolated GCP VPC (`<name>-vpc`) · Zero Attached Service Account     │
│ Ingress: ALLOW TCP/22 from IAP (35.235.240.0/20) ONLY · DENY ALL else         │
│ Egress:  DENY RFC1918/CGNAT · ALLOW TCP 80/443 & UDP 443/3478/19302-19309     │
│          DENY ALL else (blocks raw DNS:53, SMTP, SSH, C2 ports)               │
│                                                                               │
│  GCP Compute Engine VM (Ubuntu 24.04 · Shielded VM · OS Login · auto-updates) │
│  ┌─────────────────────────────────────────────────────────────────────────┐  │
│  │ Root-owned boundaries (unmodifiable by `sandbox`):                      │  │
│  │ • nftables: forces `sandbox` HTTP/HTTPS -> 127.0.0.1:8888 (fail-closed) │  │
│  │   and blocks metadata (169.254.0.0/16), RFC1918, :22/:5901/:53          │  │
│  │ • dnsmasq (127.0.0.1:53): stop-dns-rebind, blocklist, journald audit log│  │
│  │ • /etc/antigravity/admin_settings.json (proxy+CA) & Chrome policies     │  │
│  │ • /etc/systemd/system/*.service (ProtectSystem=strict, InaccessiblePaths│  │
│  └─────────────────────────────────────────────────────────────────────────┘  │
│  ┌─────────────────────────────────────────────────────────────────────────┐  │
│  │ Isolated `agy-vault` UID (0700 /data/token-vault, invisible to sandbox):│  │
│  │ • agy-token-vault (127.0.0.1:8888): vaults real Google OAuth tokens,    │  │
│  │   issues opaque placeholders to `sandbox`, injects real bearer tokens   │  │
│  │   ONLY on allowlisted Antigravity endpoints; raw TCP passthrough for    │  │
│  │   all general web browsing                                              │  │
│  └─────────────────────────────────────────────────────────────────────────┘  │
│  ┌─────────────────────────────────────────────────────────────────────────┐  │
│  │ Unprivileged `sandbox` user (NO sudo, NO SSH, holds placeholders ONLY): │  │
│  │ • Virtual Desktop (:1 via Xvfb -nolisten tcp + Xauthority + Openbox)    │  │
│  │ • Antigravity App (built-in browser + Remote Control, Turbo + JS)       │  │
│  │ • Optional Google Chrome (disabled by default; `just chrome-start`)     │  │
│  └─────────────────────────────────────────────────────────────────────────┘  │
│                                                                               │
│  Dedicated Persistent Disk (/data, nodev/nosuid; /data/downloads noexec)      │
└──────────────────────────────────────────────┬────────────────────────────────┘
                                               │ Automated daily + `just backup`
                                               ▼
                        Regional GCP Persistent Disk Snapshots (~$0.05/GiB-mo)
```

---

## Two Supported Antigravity Browser Modes

Both the **Antigravity App** and **Antigravity CLI (`agy`)** are installed on the VM:

| Mode | How it works | Best for |
| :--- | :--- | :--- |
| **Antigravity App + Built-in Browser** *(Recommended, Default)* | Open the VM desktop once via `just open`, sign into **Antigravity App**, and turn on **Settings → Environments → Remote Control**. Standalone Chrome stays stopped by default to avoid running two cookie jars at once. | Persistent isolated cookies, no Chrome remote-debugging prompts, live **Watch live / Take control** from **Antigravity Mobile** & **Web**. |
| **Antigravity CLI (`agy`) + Chrome `/browser`** *(Optional)* | Start Chrome with `just chrome-start` (or set `ENABLE_CHROME_SERVICE="true"`), enable `chrome://inspect/#remote-debugging`, and run `sudo -u sandbox -i` over `just ssh` to start `agy remote-control start --name cloud-ai-browser`. | Explicit `/browser` workflows, DevTools profiling/traces, or `evaluate_script` via Chrome DevTools MCP. |

---

## Prerequisites

Install on your laptop:
- [`gcloud`](https://cloud.google.com/sdk/docs/install) (Google Cloud CLI)
- [`tofu`](https://opentofu.org/docs/intro/install/) (OpenTofu, or `terraform`)
- [`just`](https://github.com/casey/just) (command runner)
- **VNC viewer** *(only needed during `just open`)*: **macOS** uses built-in **Screen Sharing** (no extra install); Linux/Windows can use TigerVNC, Remmina, or RealVNC.

On **macOS (Homebrew)**:
```bash
brew install --cask google-cloud-sdk
brew install opentofu just
```

---

## Setup Walkthrough

### 1. Create a Dedicated GCP Project & Enable Billing

1. Open the [Google Cloud Console](https://console.cloud.google.com) and sign in.
2. Create a **dedicated** GCP project (e.g. `cloud-ai-browser`) so no other cloud workloads share the project or project metadata.
3. Link a billing account to this project under **Billing**.

### 2. Authenticate `gcloud` & Enable APIs

Run these once from your laptop terminal (replacing `YOUR_PROJECT_ID`):

```bash
# Sign in for gcloud CLI commands (`just open`, `just ssh`, `just stop`, `just start`, `just backup`)
gcloud auth login

# Sign in for OpenTofu/Terraform (separate credential file — don't skip!)
gcloud auth application-default login

# Target your project and enable Compute Engine, IAP, and OS Login
gcloud config set project YOUR_PROJECT_ID
gcloud services enable compute.googleapis.com iap.googleapis.com oslogin.googleapis.com
```

### 3. Configure `.env`

```bash
cp .env.example .env
```

Edit `.env` and set `GCP_PROJECT_ID="YOUR_PROJECT_ID"`. Optional settings you may want to review:
- `GCP_MACHINE_TYPE="e2-medium"` for a cheaper 4 GB RAM VM (default `e2-standard-2` has 8 GB RAM).
- `REPO_REF="<commit-sha>"` to pin the exact Git commit cloned by `cloud-init`.
- `BROWSER_DENIED_DOMAINS="mail.google.com,drive.google.com,console.cloud.google.com"` to block sensitive properties across Antigravity, Chrome, and local `dnsmasq`.
- `DNS_BLOCKED_DOMAINS="oastify.com,interact.sh,burpcollaborator.net"` to NXDOMAIN-sinkhole known OAST/exfil domains.

### 4. Provision the VM

```bash
just up
```

Review the resources OpenTofu creates (dedicated isolated VPC + subnet, ingress & egress firewall rules, `/data` persistent disk + daily regional snapshot schedule, and the Shielded VM), then type `yes`.

Wait ~2–3 minutes for first-boot provisioning (`cloud-init`) to finish installing Chrome, Antigravity, `dnsmasq`, `nftables`, and the virtual desktop. Watch progress live over IAP:

```bash
just logs-bootstrap
```

*(Look for `Runtime installation complete.` and cloud-init reaching `finish: modules-final`.)*

### 5. First-Time Sign-In, Pairing & Golden Snapshot

1. Open an ephemeral, password-authenticated native VNC session over GCP IAP:
   ```bash
   just open
   ```
   Your terminal prints a fresh random **one-time VNC password** and launches macOS Screen Sharing to `vnc://127.0.0.1:5901` (on Linux/Windows, point TigerVNC/Remmina to `127.0.0.1:5901`). Keep the terminal open while signing in, then press `Ctrl+C`—`x11vnc` terminates immediately on the VM.
2. **Antigravity App** auto-starts on the desktop via `antigravity-app.service`:
   - Sign in with your Google Account, open **Settings → Environments → Remote Control**, and toggle **Enable Remote Control** on.
   - Scan the pairing QR code from **Antigravity Mobile** (Android / iOS), or select your VM from the device switcher at https://antigravity.google.com.
   - *(Optional `agy` CLI mode:)* Run `just chrome-start`, enable `chrome://inspect/#remote-debugging` in Chrome on the desktop, and run `sudo -u sandbox -i` over `just ssh` to start `agy remote-control start --name cloud-ai-browser`.
3. **Take a clean golden snapshot** right after setup (before browsing untrusted sites):
   ```bash
   just backup golden
   ```

Once paired, press `Ctrl+C` to close `just open` and drive the sandbox from **Antigravity Web** or **Antigravity Mobile** with no VPN or `gcloud` running on your devices. Stopping and starting the VM (`just stop` / `just start`) brings Antigravity Remote Control back online automatically.

---

## Day-to-Day Commands

```bash
just status           # Check whether the VM is RUNNING or TERMINATED
just stop             # Stop compute when idle (pay only for /data disk + snapshots)
just start            # Resume the VM (auto-starts Token-Vault proxy, desktop, and Antigravity App)
just open             # Start an on-demand authenticated native VNC session over IAP
just ssh              # Open an admin OS Login shell on the VM over IAP
just logs-bootstrap   # Tail cloud-init first-boot logs over IAP
just logs-dns         # Tail root-only dnsmasq DNS query audit logs
just vault-status     # Show Token-Vault Forward Proxy status & non-sensitive vaulted token counts
just vault-logs       # Tail root-only Token-Vault Proxy audit logs (never prints secret tokens)
just vault-restart    # Restart the Token-Vault Forward Proxy and re-sync public CA trust
just sync-allowlist   # Push Antigravity MDM, Chrome managed policy, and dnsmasq blocklist from .env
just app-start        # Start Antigravity App via root-owned systemd unit
just app-stop         # Stop Antigravity App cleanly via systemd
just app-restart      # Restart Antigravity App via systemd
just app-status       # Check Antigravity App systemd service status
just chrome-start     # Start optional standalone Google Chrome (for `agy /browser`)
just chrome-stop      # Stop standalone Google Chrome
just backup [label]   # Take a regional GCP Persistent Disk snapshot of /data (no VM credentials)
just snapshots        # List GCP Persistent Disk snapshots for /data
just restore [snap]   # Restore a GCP snapshot onto /data (takes a pre-restore safety snapshot first)
just test             # Run the local Go unit & integration test suite for the Token-Vault Proxy
just destroy          # Delete the VM, VPC, firewall rules, and /data disk (keeps auto snapshots)
```

### Upgrading an Existing VM to Token-Vault

If your VM was previously signed into Antigravity **before** `ENABLE_TOKEN_VAULT="true"`, `~sandbox/.gemini` may still hold an unvaulted Google OAuth refresh token from before the upgrade. After reprovisioning with `ENABLE_TOKEN_VAULT="true"`, sign out of Antigravity App (and `agy logout` if using the CLI), sign back in through `just open` so the Token-Vault proxy captures the new session and issues placeholders, verify `refresh_tokens=1` with `just vault-status`, and take a fresh `just backup golden`.

---

## Security Summary

- **Privilege & OAuth token separation:** Admin SSH uses GCP OS Login (`enable-oslogin=TRUE`, `block-project-ssh-keys=TRUE`, `serial-port-enable=FALSE`). The `sandbox` runtime user has **no `sudo`**, locked password, `DenyUsers sandbox agy-vault` in `sshd`, and cannot access `/data/token-vault` (`0700 agy-vault:agy-vault` + systemd `InaccessiblePaths=-/data/token-vault`). Real Google OAuth tokens live exclusively inside `agy-vault`; `sandbox` only ever receives opaque placeholders (`ya29.agyvault_*` / `1//agyvault_*`), and real tokens are injected strictly onto allowlisted Antigravity endpoints (never GCP APIs like `compute`/`storage`/`secretmanager.googleapis.com` or `www.googleapis.com/storage/*`).
- **Network containment:** Dedicated isolated VPC with deny-all ingress (except IAP TCP/22) and allowlisted egress (blocking RFC 1918/CGNAT, external DNS:53, SMTP, outbound SSH, and arbitrary ports). Root-owned `nftables` forces all `sandbox` HTTP/HTTPS egress fail-closed through `127.0.0.1:8888` (allowing direct WebRTC UDP for Remote Control) and blocks both `sandbox` and `agy-vault` from GCP metadata (`169.254.0.0/16`, `fd20:ce::254`), private networks, `:22`, `:5901`, and direct DNS. Local root-owned `dnsmasq` enforces `stop-dns-rebind`, sinkholes denied domains, and writes tamper-proof DNS query logs to journald. Chrome DoH and QUIC are disabled via managed policy.
- **On-demand native VNC:** `x11vnc` does not run 24/7, `noVNC`/`websockify` are not installed, `Xvfb` enforces `Xauthority` (`-nolisten tcp`, no `-ac`), and `just open` uses a fresh one-time password + `-noshared` over IAP SSH.
- **Zero backup secrets on VM:** Backups use regional GCP Persistent Disk snapshots (automated daily schedule + manual `just backup`) managed via the GCP API from your laptop. `/data/token-vault` and `/data/gemini` live on the same `/data` disk so placeholder mappings always stay synchronized across snapshots and restores.
- **Automatic updates:** `unattended-upgrades` keeps Ubuntu security patches, Google Chrome (via Google's GPG-signed APT repo), and Antigravity App updated automatically.
- **No secrets in Git:** `.env`, `*.tfvars`, and Terraform state files are gitignored. Never commit `.env` or state files.

## License

MIT

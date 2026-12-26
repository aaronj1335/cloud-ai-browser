# cloud-ai-browser

A dedicated **Google Cloud (GCP Compute Engine)** VM sandbox for running a persistent, authenticated browser driven by **Google Antigravity**—with **zero public inbound ports** and **zero VPN or network-stack changes** on your laptop or phone.

## Why This Exists

Running an AI-driven browser on your personal laptop mixes agent sessions with your daily browser profile, files, and local network. Moving the browser and Antigravity into an isolated GCP VM gives you:

- **Day-to-day control from any device (laptop or phone):** Use **Antigravity Web** (`antigravity.google.com`) or **Antigravity Mobile** (Android / iOS) via **Remote Control**—including live browser streaming and takeover—over Antigravity's outbound encrypted connection.
- **Zero client VPN or network modifications:** Initial setup and occasional desktop access use **GCP Identity-Aware Proxy (IAP)** through `gcloud compute ssh --tunnel-through-iap`, which runs inside a single terminal process and disappears the moment you close it.
- **Zero public inbound ports:** An explicit deny-all firewall rule blocks public internet traffic; only Google's IAP range (`35.235.240.0/20`) can reach SSH, gated by your Google IAM login.
- **Low idle cost:** Pause the VM with `just stop` when you're not using it (your persistent `/data` disk stays intact for ~$4–5/month).

## Architecture

```text
Your Phone / Laptop (Day-to-Day — No VPN, No CLI Needed)
  └── Antigravity Mobile / Web ──► Encrypted Remote Control Relay ──┐
                                                                    │
Your Laptop (Initial Setup / Maintenance Only)                      │
  └── Browser (http://127.0.0.1:6080)                               │
        └── `just open` (gcloud IAP SSH tunnel, no VPN)             │
              │                                                     │
┌─────────────▼─────────────────────────────────────────────────────▼──────────┐
│ GCP Compute Engine VM (Ubuntu 24.04)                                         │
│ Firewall: ALLOW TCP/22 from IAP (35.235.240.0/20) ONLY · DENY ALL else       │
│                                                                              │
│  ┌────────────────────────────────────────────────────────────────────────┐  │
│  │ Lightweight Desktop (:1 via Xvfb + Openbox)                            │  │
│  │ • Antigravity App (built-in browser + Remote Control)                  │  │
│  │ • Google Chrome (for `agy` / `/browser`)                               │  │
│  │ • x11vnc + noVNC bound strictly to 127.0.0.1:6080                      │  │
│  └────────────────────────────────────────────────────────────────────────┘  │
│                                                                              │
│  Dedicated Persistent Disk (/data): browser profiles & Antigravity state     │
└──────────────────────────────────────────────┬───────────────────────────────┘
                                               │ (optional `just backup` / `restore`)
                                               ▼
                               Encrypted `restic` backups (Cloudflare R2 / S3 / B2)
```

---

## Two Supported Antigravity Browser Modes

Both the **Antigravity App** and **Antigravity CLI (`agy`)** are installed on the VM:

| Mode | How it works | Best for |
| :--- | :--- | :--- |
| **Antigravity App + Built-in Browser** *(Recommended)* | Open the VM desktop once via `just open`, launch **Antigravity App**, sign in, and turn on **Settings → Environments → Remote Control**. | Persistent isolated cookies, no Chrome remote-debugging prompts, live **Watch live / Take control** from **Antigravity Mobile** & **Web**. |
| **Antigravity CLI (`agy`) + Chrome `/browser`** | Run `agy remote-control start --name cloud-ai-browser` over `just ssh`. Enable `chrome://inspect/#remote-debugging` in Chrome on the desktop. | Explicit `/browser` workflows or DevTools profiling/traces. |

---

## Prerequisites

Install on your laptop:
- [`gcloud`](https://cloud.google.com/sdk/docs/install) (Google Cloud CLI)
- [`tofu`](https://opentofu.org/docs/intro/install/) (OpenTofu, or `terraform`)
- [`just`](https://github.com/casey/just) (command runner)

On **macOS (Homebrew)**:
```bash
brew install --cask google-cloud-sdk
brew install opentofu just
```

---

## Setup Walkthrough

### 1. Create a GCP Project & Enable Billing

1. Open the [Google Cloud Console](https://console.cloud.google.com) and sign in.
2. Click the project dropdown in the top-left bar → **New Project**, name it (e.g. `cloud-ai-browser`), and click **Create**.
3. Select the new project in that dropdown and copy its **Project ID** (lowercase with hyphens/numbers, e.g. `cloud-ai-browser-452100`).
4. In the left menu (`☰`), go to **Billing** and link a billing account to this project.

### 2. Authenticate `gcloud` & Enable APIs

Run these once from your laptop terminal (replacing `YOUR_PROJECT_ID`):

```bash
# Sign in for gcloud CLI commands (`just open`, `just ssh`, `just stop`, `just start`)
gcloud auth login

# Sign in for OpenTofu/Terraform (separate credential file — don't skip!)
gcloud auth application-default login

# Target your project and enable Compute Engine + IAP
gcloud config set project YOUR_PROJECT_ID
gcloud services enable compute.googleapis.com iap.googleapis.com
```

### 3. Configure `.env`

```bash
cp .env.example .env
```

Edit `.env` and set `GCP_PROJECT_ID="YOUR_PROJECT_ID"` (all other defaults work out of the box—optionally set `GCP_MACHINE_TYPE="e2-medium"` for a cheaper 4 GB RAM VM, and set `BROWSER_ALLOWED_DOMAINS="github.com,docs.python.org"` to pre-configure the Antigravity browser domain allowlist automatically on boot).

### 4. Provision the VM

```bash
just up
```

Review the 4 resources OpenTofu creates (`google_compute_disk`, two `google_compute_firewall` rules for IAP SSH + deny-all ingress, and `google_compute_instance`), then type `yes`.

Wait ~2–3 minutes for first-boot provisioning (`cloud-init`) to finish installing Chrome, Antigravity, and the virtual desktop. You can watch progress live over IAP:

```bash
just logs-bootstrap
```

*(Look for `Runtime installation complete.` and cloud-init reaching `finish: modules-final`.)*

### 5. First-Time Sign-In & Pair Your Phone

1. Open the VM desktop over a temporary GCP IAP tunnel:
   ```bash
   just open
   ```
   This forwards `127.0.0.1:6080` to the VM's noVNC desktop and opens it in your browser. Keep the terminal open while signing in, then press `Ctrl+C` when done.
2. **Antigravity App** auto-starts on the desktop via `antigravity-app.service` (if you closed it, right-click anywhere on the desktop to relaunch it):
   - **Recommended (Antigravity App):** Sign in with your Google Account, open **Settings → Environments → Remote Control**, and toggle **Enable Remote Control** on.
   - Scan the pairing QR code from **Antigravity Mobile** (Android / iOS), or select your VM from the device switcher at https://antigravity.google.com.
   - *(Optional `agy` CLI mode:)* Right-click the desktop to launch **Google Chrome**, open `chrome://inspect/#remote-debugging`, enable **Allow remote debugging for this browser instance**, and run `agy remote-control start --name cloud-ai-browser` over `just ssh`.
3. Verify or update **Browser Actuation Rules**: any domains you listed in `BROWSER_ALLOWED_DOMAINS` (and `BROWSER_DENIED_DOMAINS` / `BROWSER_DENY_DOWNLOADS`) in `.env` are applied automatically during provisioning to both Antigravity App and `agy` CLI. To update them later on a running VM, edit `.env` and run `just sync-allowlist` (see [`config/antigravity/README.md`](config/antigravity/README.md)).

Once paired, you can close `just open` and drive the sandbox from **Antigravity Web** or **Antigravity Mobile** with no VPN or `gcloud` running on your devices. Because `antigravity-app.service` starts automatically on boot and stops cleanly on shutdown, stopping and starting the VM (via `just stop`/`just start` or the Google Cloud mobile app) brings Antigravity Remote Control back online automatically.

---

## Day-to-Day Commands

```bash
just status           # Check whether the VM is RUNNING or TERMINATED
just stop             # Stop compute when idle (cleanly stops Antigravity App; pay only for disk)
just start            # Resume the VM (auto-starts desktop, Chrome, and Antigravity App)
just open             # Temporarily open the VM desktop at http://127.0.0.1:6080 via IAP
just ssh              # Open an interactive shell on the VM via IAP
just sync-allowlist   # Push BROWSER_* allowlist rules from .env to the VM and restart Antigravity App
just app-start        # Start Antigravity App on the VM via systemd
just app-stop         # Stop Antigravity App cleanly on the VM via systemd
just app-restart      # Restart Antigravity App on the VM via systemd
just app-status       # Check Antigravity App systemd service status
just logs-bootstrap   # Tail cloud-init first-boot logs via IAP
just backup           # Optional: encrypted restic snapshot of /data to R2/S3/B2
just restore          # Optional: restore latest encrypted restic snapshot onto a new VM
just destroy          # Delete the VM, disk, and firewall rules (run `just backup` first!)
```

---

## Security Notes

- **Zero public ports:** [`terraform/main.tf`](terraform/main.tf) blocks all public inbound traffic (`priority = 100`) and allows TCP port 22 strictly from Google's IAP forwarding range `35.235.240.0/20` (`priority = 90`), authenticated via your Google Cloud IAM permissions.
- **Localhost-only VNC:** `x11vnc` and `noVNC` bind exclusively to `127.0.0.1` inside the VM and are only reachable while you actively run an IAP SSH port-forward (`just open`).
- **No secrets in Git:** `.env`, `*.tfvars`, and Terraform state files are gitignored. Never commit credentials or browser profiles.
- **Prompt-injection defense:** Always configure Antigravity's Browser Actuation Rules to allowlist only trusted domains, and treat this VM as isolated from your personal laptop.
- **Linux keyring note for profile portability:** By default Chrome encrypts cookies using a local keyring tied to the machine. If you want Chrome cookies to restore cleanly onto a freshly rebuilt VM via `restic`, you can set `CHROME_PASSWORD_STORE=basic` in `.env` (only advisable because this VM is a dedicated single-purpose sandbox and `restic` backups are encrypted at rest).

## License

MIT

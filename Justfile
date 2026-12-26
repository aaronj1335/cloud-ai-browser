# GCP + IAP interface for cloud-ai-browser
# Usage: just up | just open | just ssh | just stop | just start | just status

set shell := ["bash", "-euo", "pipefail", "-c"]
set dotenv-load := true

gcp_project := env_var_or_default("GCP_PROJECT_ID", "")
gcp_region := env_var_or_default("GCP_REGION", "us-west1")
gcp_zone := env_var_or_default("GCP_ZONE", "us-west1-a")
gcp_instance := env_var_or_default("GCP_INSTANCE_NAME", "cloud-ai-browser")
gcp_machine_type := env_var_or_default("GCP_MACHINE_TYPE", "e2-standard-2")
sandbox_user := env_var_or_default("SANDBOX_USER", "sandbox")
local_novnc_port := env_var_or_default("LOCAL_NOVNC_PORT", "6080")

default:
    @just --list

# Provision and boot the GCP sandbox VM, persistent /data disk, and IAP firewall rules
up:
    #!/usr/bin/env bash
    set -euo pipefail
    TF_BIN="$(command -v tofu || command -v terraform)"
    export TF_VAR_gcp_project_id="${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    export TF_VAR_gcp_region="${GCP_REGION:-us-west1}"
    export TF_VAR_gcp_zone="${GCP_ZONE:-us-west1-a}"
    export TF_VAR_instance_name="${GCP_INSTANCE_NAME:-cloud-ai-browser}"
    export TF_VAR_machine_type="${GCP_MACHINE_TYPE:-e2-standard-2}"
    export TF_VAR_sandbox_user="${SANDBOX_USER:-sandbox}"
    export TF_VAR_screen_resolution="${SCREEN_RESOLUTION:-1440x900x24}"
    export TF_VAR_chrome_password_store="${CHROME_PASSWORD_STORE:-}"
    export TF_VAR_browser_allowed_domains="${BROWSER_ALLOWED_DOMAINS:-}"
    export TF_VAR_browser_denied_domains="${BROWSER_DENIED_DOMAINS:-}"
    export TF_VAR_browser_download_allowed_domains="${BROWSER_DOWNLOAD_ALLOWED_DOMAINS:-}"
    export TF_VAR_browser_deny_downloads="${BROWSER_DENY_DOWNLOADS:-true}"
    export TF_VAR_browser_strict_allowlist="${BROWSER_STRICT_ALLOWLIST:-false}"
    "${TF_BIN}" -chdir=terraform init
    "${TF_BIN}" -chdir=terraform apply

# Stop compute while preserving persistent /data disk (pay pennies/day while idle)
stop:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute instances stop "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}"

# Resume a stopped GCP sandbox
start:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute instances start "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}"

# Show current GCP VM status (RUNNING, TERMINATED, etc.)
status:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute instances describe "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --format="table(name,zone.basename(),machineType.basename(),status)"

# Tear down all GCP resources (VM, persistent /data disk, firewall rules). Run `just backup` first!
destroy:
    #!/usr/bin/env bash
    set -euo pipefail
    TF_BIN="$(command -v tofu || command -v terraform)"
    export TF_VAR_gcp_project_id="${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    export TF_VAR_gcp_region="${GCP_REGION:-us-west1}"
    export TF_VAR_gcp_zone="${GCP_ZONE:-us-west1-a}"
    export TF_VAR_instance_name="${GCP_INSTANCE_NAME:-cloud-ai-browser}"
    export TF_VAR_machine_type="${GCP_MACHINE_TYPE:-e2-standard-2}"
    "${TF_BIN}" -chdir=terraform destroy

# Connect to the sandbox over GCP IAP SSH (zero public ports, no VPN/network changes)
ssh:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap

# Forward the private noVNC desktop to localhost over GCP IAP and open it in your browser
open:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    PORT="{{local_novnc_port}}"
    URL="http://127.0.0.1:${PORT}/vnc.html?autoconnect=1&resize=remote"

    # Wait in the background until the IAP tunnel + remote noVNC responds, then open browser
    (
      for _ in $(seq 1 60); do
        if curl -sf --max-time 1 "http://127.0.0.1:${PORT}/vnc.html" >/dev/null 2>&1; then
          if command -v open >/dev/null 2>&1; then
            open "${URL}"
          elif command -v xdg-open >/dev/null 2>&1; then
            xdg-open "${URL}"
          fi
          break
        fi
        sleep 0.5
      done
    ) &
    OPENER_PID=$!
    trap 'kill "${OPENER_PID}" 2>/dev/null || true' EXIT INT TERM

    echo "Opening GCP IAP tunnel to {{gcp_instance}} -> ${URL}"
    echo "Keep this terminal open while using the desktop; press Ctrl+C to close."
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -N -o ExitOnForwardFailure=yes -L "127.0.0.1:${PORT}:127.0.0.1:6080"

# Tail cloud-init bootstrap progress on first boot over GCP IAP SSH
logs-bootstrap:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      --command="sudo tail -n 100 -f /var/log/cloud-init-output.log"

# Push BROWSER_* domain allowlist settings from .env to a running VM and restart Antigravity App
sync-allowlist:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    {
      printf 'export SANDBOX_USER=%q\n' "${SANDBOX_USER:-sandbox}"
      printf 'export BROWSER_ALLOWED_DOMAINS=%q\n' "${BROWSER_ALLOWED_DOMAINS:-}"
      printf 'export BROWSER_DENIED_DOMAINS=%q\n' "${BROWSER_DENIED_DOMAINS:-}"
      printf 'export BROWSER_DOWNLOAD_ALLOWED_DOMAINS=%q\n' "${BROWSER_DOWNLOAD_ALLOWED_DOMAINS:-}"
      printf 'export BROWSER_DENY_DOWNLOADS=%q\n' "${BROWSER_DENY_DOWNLOADS:-true}"
      printf 'export BROWSER_STRICT_ALLOWLIST=%q\n' "${BROWSER_STRICT_ALLOWLIST:-false}"
      cat provision/configure-browser-allowlist.sh
    } | gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -T sudo bash -s
    just app-restart

# Start Antigravity App on the VM via systemd
app-start:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      --command='XDG_RUNTIME_DIR="/run/user/$(id -u)" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus" systemctl --user start antigravity-app.service'

# Stop Antigravity App cleanly on the VM via systemd
app-stop:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      --command='XDG_RUNTIME_DIR="/run/user/$(id -u)" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus" systemctl --user stop antigravity-app.service'

# Restart Antigravity App on the VM via systemd
app-restart:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      --command='XDG_RUNTIME_DIR="/run/user/$(id -u)" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus" systemctl --user restart antigravity-app.service'

# Show Antigravity App systemd service status on the VM
app-status:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{sandbox_user}}@{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      --command='XDG_RUNTIME_DIR="/run/user/$(id -u)" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus" systemctl --user status antigravity-app.service --no-pager'

# Encrypted off-cloud backup of /data via restic (over GCP IAP SSH)
backup:
    ./scripts/backup-state.sh

# Restore encrypted /data snapshot onto a freshly provisioned GCP sandbox
restore snapshot="latest":
    ./scripts/restore-state.sh "{{snapshot}}"

# Validate shell scripts and OpenTofu syntax locally
lint:
    bash -n provision/*.sh scripts/*.sh
    if command -v shellcheck >/dev/null 2>&1; then shellcheck provision/*.sh scripts/*.sh; fi
    if command -v tofu >/dev/null 2>&1; then tofu -chdir=terraform fmt -check; fi

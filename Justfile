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
local_vnc_port := env_var_or_default("LOCAL_VNC_PORT", "5901")

default:
    @just --list

# Provision and boot the GCP sandbox VM, isolated VPC, egress firewall, persistent /data disk, and snapshot policy
up:
    #!/usr/bin/env bash
    set -euo pipefail
    TF_BIN="$(command -v tofu || command -v terraform)"
    export TF_VAR_gcp_project_id="${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    export TF_VAR_gcp_region="${GCP_REGION:-us-west1}"
    export TF_VAR_gcp_zone="${GCP_ZONE:-us-west1-a}"
    export TF_VAR_instance_name="${GCP_INSTANCE_NAME:-cloud-ai-browser}"
    export TF_VAR_machine_type="${GCP_MACHINE_TYPE:-e2-standard-2}"
    export TF_VAR_repo_ref="${REPO_REF:-}"
    export TF_VAR_enable_oslogin="${ENABLE_OSLOGIN:-true}"
    export TF_VAR_enable_oslogin_2fa="${ENABLE_OSLOGIN_2FA:-false}"
    export TF_VAR_enable_snapshot_schedule="${ENABLE_SNAPSHOT_SCHEDULE:-true}"
    export TF_VAR_sandbox_user="${SANDBOX_USER:-sandbox}"
    export TF_VAR_screen_resolution="${SCREEN_RESOLUTION:-1440x900x24}"
    export TF_VAR_chrome_password_store="${CHROME_PASSWORD_STORE:-}"
    export TF_VAR_enable_chrome_service="${ENABLE_CHROME_SERVICE:-false}"
    export TF_VAR_antigravity_permission_preset="${ANTIGRAVITY_PERMISSION_PRESET:-turbo}"
    export TF_VAR_browser_js_execution_policy="${BROWSER_JS_EXECUTION_POLICY:-not_enforced}"
    export TF_VAR_antigravity_disable_plugins="${ANTIGRAVITY_DISABLE_PLUGINS:-false}"
    export TF_VAR_antigravity_disable_marketplace="${ANTIGRAVITY_DISABLE_MARKETPLACE:-true}"
    export TF_VAR_browser_allowed_domains="${BROWSER_ALLOWED_DOMAINS:-}"
    export TF_VAR_browser_denied_domains="${BROWSER_DENIED_DOMAINS:-}"
    export TF_VAR_dns_blocked_domains="${DNS_BLOCKED_DOMAINS:-}"
    export TF_VAR_browser_download_allowed_domains="${BROWSER_DOWNLOAD_ALLOWED_DOMAINS:-}"
    export TF_VAR_browser_deny_downloads="${BROWSER_DENY_DOWNLOADS:-true}"
    export TF_VAR_browser_strict_allowlist="${BROWSER_STRICT_ALLOWLIST:-false}"
    export TF_VAR_enable_token_vault="${ENABLE_TOKEN_VAULT:-true}"
    export TF_VAR_token_vault_port="${TOKEN_VAULT_PORT:-8888}"
    export TF_VAR_token_vault_extra_allowed_hosts="${TOKEN_VAULT_EXTRA_ALLOWED_HOSTS:-}"
    "${TF_BIN}" -chdir=terraform init
    "${TF_BIN}" -chdir=terraform apply

# Stop compute while preserving persistent /data disk (pay only for disk + snapshots while idle)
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

# Tear down all GCP resources (VM, VPC, firewall rules, persistent /data disk). Run `just backup` first!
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

# Open an admin OS Login shell on the VM over GCP IAP SSH (agent/X11 forwarding disabled)
ssh:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes

# Start an ephemeral, password-authenticated native VNC session over GCP IAP (no 24/7 VNC, no laptop browser risk)
open:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    PORT="{{local_vnc_port}}"
    VNC_URL="vnc://127.0.0.1:${PORT}"

    # Generate an 8-char random one-time VNC password (standard RFB VNCAuth length)
    VNC_PASSWORD="$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-8)"

    TMP_DIR="$(mktemp -d)"
    PASS_FIFO="${TMP_DIR}/vnc.fifo"
    mkfifo -m 0600 "${PASS_FIFO}"
    exec 3<>"${PASS_FIFO}"
    printf '%s\n' "${VNC_PASSWORD}" >&3

    cleanup() {
      exec 3>&- 2>/dev/null || true
      rm -rf "${TMP_DIR}"
    }
    trap cleanup EXIT INT TERM

    echo "================================================================"
    echo "On-demand native VNC over GCP IAP -> ${VNC_URL}"
    echo "One-time VNC password: ${VNC_PASSWORD}"
    echo "Keep this terminal open while using the desktop; Ctrl+C stops x11vnc."
    echo "================================================================"

    OPENED="false"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -T \
      -o ExitOnForwardFailure=yes \
      -o ForwardAgent=no \
      -o ForwardX11=no \
      -o IdentitiesOnly=yes \
      -o ServerAliveInterval=15 \
      -o ServerAliveCountMax=3 \
      -L "127.0.0.1:${PORT}:127.0.0.1:5901" \
      sudo /opt/cloud-ai-browser/provision/vnc-session.sh \
      3>&- <"${PASS_FIFO}" | while IFS= read -r line; do
        if [[ "${line}" == "VNC_READY" ]] && [[ "${OPENED}" == "false" ]]; then
          OPENED="true"
          if [[ "$(uname -s)" == "Darwin" ]] && command -v open >/dev/null 2>&1; then
            echo "Launching macOS Screen Sharing (${VNC_URL})..."
            open "${VNC_URL}"
          else
            echo "Connect your VNC viewer (e.g. TigerVNC / Remmina) to 127.0.0.1:${PORT}"
          fi
        else
          printf '%s\n' "${line}"
        fi
      done 3>&-

# Tail cloud-init bootstrap progress on first boot over GCP IAP SSH
logs-bootstrap:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo tail -n 100 -f /var/log/cloud-init-output.log"

# Tail root-only dnsmasq DNS query audit logs (tamper-proof from the sandbox user)
logs-dns lines="100":
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo journalctl -u dnsmasq -n {{lines}} -f --no-pager"

# Push Antigravity MDM, Chrome managed policy, and dnsmasq blocklist settings from .env to a running VM
sync-allowlist:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    {
      printf 'export SANDBOX_USER=%q\n' "${SANDBOX_USER:-sandbox}"
      printf 'export ANTIGRAVITY_PERMISSION_PRESET=%q\n' "${ANTIGRAVITY_PERMISSION_PRESET:-turbo}"
      printf 'export BROWSER_JS_EXECUTION_POLICY=%q\n' "${BROWSER_JS_EXECUTION_POLICY:-not_enforced}"
      printf 'export ANTIGRAVITY_DISABLE_PLUGINS=%q\n' "${ANTIGRAVITY_DISABLE_PLUGINS:-false}"
      printf 'export ANTIGRAVITY_DISABLE_MARKETPLACE=%q\n' "${ANTIGRAVITY_DISABLE_MARKETPLACE:-true}"
      printf 'export BROWSER_ALLOWED_DOMAINS=%q\n' "${BROWSER_ALLOWED_DOMAINS:-}"
      printf 'export BROWSER_DENIED_DOMAINS=%q\n' "${BROWSER_DENIED_DOMAINS:-}"
      printf 'export DNS_BLOCKED_DOMAINS=%q\n' "${DNS_BLOCKED_DOMAINS:-}"
      printf 'export BROWSER_DOWNLOAD_ALLOWED_DOMAINS=%q\n' "${BROWSER_DOWNLOAD_ALLOWED_DOMAINS:-}"
      printf 'export BROWSER_DENY_DOWNLOADS=%q\n' "${BROWSER_DENY_DOWNLOADS:-true}"
      printf 'export BROWSER_STRICT_ALLOWLIST=%q\n' "${BROWSER_STRICT_ALLOWLIST:-false}"
      printf 'export ENABLE_TOKEN_VAULT=%q\n' "${ENABLE_TOKEN_VAULT:-true}"
      printf 'export TOKEN_VAULT_PORT=%q\n' "${TOKEN_VAULT_PORT:-8888}"
      cat provision/configure-browser-allowlist.sh
    } | gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -T -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes sudo bash -s

    {
      printf 'export SANDBOX_USER=%q\n' "${SANDBOX_USER:-sandbox}"
      printf 'export BROWSER_DENIED_DOMAINS=%q\n' "${BROWSER_DENIED_DOMAINS:-}"
      printf 'export DNS_BLOCKED_DOMAINS=%q\n' "${DNS_BLOCKED_DOMAINS:-}"
      cat provision/configure-network-sandbox.sh
    } | gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -T -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes sudo bash -s -- --dns-only

    just app-restart

# Show Token-Vault Forward Proxy systemd status and non-sensitive vaulted token counts
vault-status:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl status agy-token-vault.service --no-pager; echo '---'; sudo -u agy-vault /usr/local/bin/agy-token-vault --vault-dir /data/token-vault --status"

# Tail root-only Token-Vault Forward Proxy audit logs (never logs secret token values)
vault-logs lines="100":
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo journalctl -u agy-token-vault -n {{lines}} -f --no-pager"

# Restart the Token-Vault Forward Proxy via root-owned systemd unit
vault-restart:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl restart agy-token-vault-init.service agy-token-vault.service"

# Start Antigravity App on the VM via root-owned systemd unit
app-start:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl start antigravity-app.service"

# Stop Antigravity App cleanly on the VM via root-owned systemd unit
app-stop:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl stop antigravity-app.service"

# Restart Antigravity App on the VM via root-owned systemd unit
app-restart:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl restart antigravity-app.service"

# Show Antigravity App systemd service status on the VM
app-status:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl status antigravity-app.service --no-pager"

# Start optional standalone Google Chrome on the VM (for agy /browser mode)
chrome-start:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl start browser-chrome.service"

# Stop standalone Google Chrome on the VM
chrome-stop:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute ssh "{{gcp_instance}}" \
      --zone="{{gcp_zone}}" \
      --project="{{gcp_project}}" \
      --tunnel-through-iap \
      -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes -o ClearAllForwardings=yes \
      "sudo systemctl stop browser-chrome.service"

# Create a regional GCP Persistent Disk snapshot of /data (zero backup credentials on VM)
backup label="manual":
    ./scripts/backup-state.sh "{{label}}"

# List GCP Persistent Disk snapshots for /data
snapshots:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${GCP_PROJECT_ID:?Set GCP_PROJECT_ID in .env}"
    gcloud compute snapshots list \
      --project="{{gcp_project}}" \
      --filter="labels.disk={{gcp_instance}}-data" \
      --sort-by="~creationTimestamp" \
      --format="table(name,status,storageBytes.size(),creationTimestamp)"

# Restore a GCP Persistent Disk snapshot onto /data (takes a pre-restore safety snapshot first)
restore snapshot="latest":
    ./scripts/restore-state.sh "{{snapshot}}"

# Run the offline Go test suite (with race detector) for the Token-Vault Forward Proxy
test:
    cd proxy && GOPROXY=off go test -race -v ./...

# Validate shell scripts, Go proxy code, and OpenTofu syntax locally
lint:
    bash -n provision/*.sh scripts/*.sh
    if command -v shellcheck >/dev/null 2>&1; then shellcheck provision/*.sh scripts/*.sh; fi
    if command -v go >/dev/null 2>&1; then (cd proxy && GOPROXY=off go vet ./... && GOPROXY=off go test -race ./...); fi
    if command -v tofu >/dev/null 2>&1; then tofu -chdir=terraform fmt -check; fi

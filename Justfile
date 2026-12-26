# Unified provider-agnostic interface for cloud-ai-browser
# Usage: just up gcp | just up fly | just stop gcp | just start gcp | just open | just ssh

set shell := ["bash", "-euo", "pipefail", "-c"]
set dotenv-load := true

ts_hostname := env_var_or_default("TS_HOSTNAME", "cloud-ai-browser")
ts_tailnet := env_var_or_default("TS_TAILNET_DOMAIN", "")
sandbox_user := env_var_or_default("SANDBOX_USER", "sandbox")
gcp_project := env_var_or_default("GCP_PROJECT_ID", "")
gcp_zone := env_var_or_default("GCP_ZONE", "us-west1-a")
fly_app := env_var_or_default("FLY_APP_NAME", "cloud-ai-browser")

default:
    @just --list

# Provision and boot the sandbox on the chosen provider (gcp | fly)
up provider:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{provider}}" in
      gcp)
        TF_BIN="$(command -v tofu || command -v terraform)"
        export TF_VAR_ts_authkey="${TS_AUTHKEY:?Set TS_AUTHKEY in .env}"
        export TF_VAR_ts_hostname="${TS_HOSTNAME:-cloud-ai-browser}"
        export TF_VAR_ts_exit_node="${TS_EXIT_NODE:-}"
        export TF_VAR_screen_resolution="${SCREEN_RESOLUTION:-1440x900x24}"
        export TF_VAR_chrome_password_store="${CHROME_PASSWORD_STORE:-}"
        "${TF_BIN}" -chdir=providers/gcp init
        "${TF_BIN}" -chdir=providers/gcp apply
        ;;
      fly)
        ./providers/fly/deploy.sh
        ;;
      *)
        echo "Unsupported provider '{{provider}}'. Expected: gcp | fly" >&2
        exit 1
        ;;
    esac

# Stop compute while preserving persistent /data volume (gcp | fly)
stop provider:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{provider}}" in
      gcp)
        gcloud compute instances stop "{{ts_hostname}}" \
          --zone="{{gcp_zone}}" \
          --project="{{gcp_project}}"
        ;;
      fly)
        MACHINE_ID="$(flyctl machines list --app "{{fly_app}}" --json | jq -r '.[0].id')"
        flyctl machine stop "${MACHINE_ID}" --app "{{fly_app}}"
        ;;
      *)
        echo "Unsupported provider '{{provider}}'. Expected: gcp | fly" >&2
        exit 1
        ;;
    esac

# Resume a stopped sandbox (gcp | fly)
start provider:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{provider}}" in
      gcp)
        gcloud compute instances start "{{ts_hostname}}" \
          --zone="{{gcp_zone}}" \
          --project="{{gcp_project}}"
        ;;
      fly)
        MACHINE_ID="$(flyctl machines list --app "{{fly_app}}" --json | jq -r '.[0].id')"
        flyctl machine start "${MACHINE_ID}" --app "{{fly_app}}"
        ;;
      *)
        echo "Unsupported provider '{{provider}}'. Expected: gcp | fly" >&2
        exit 1
        ;;
    esac

# Tear down all resources for a provider (gcp | fly). Run `just backup` first!
destroy provider:
    #!/usr/bin/env bash
    set -euo pipefail
    case "{{provider}}" in
      gcp)
        TF_BIN="$(command -v tofu || command -v terraform)"
        export TF_VAR_ts_authkey="${TS_AUTHKEY:-placeholder}"
        "${TF_BIN}" -chdir=providers/gcp destroy
        ;;
      fly)
        flyctl apps destroy "{{fly_app}}"
        ;;
      *)
        echo "Unsupported provider '{{provider}}'. Expected: gcp | fly" >&2
        exit 1
        ;;
    esac

# Connect to the sandbox over Tailscale SSH (zero public SSH ports)
ssh:
    ssh "{{sandbox_user}}@{{ts_hostname}}"

# Open the private noVNC browser desktop over Tailscale HTTPS
open:
    #!/usr/bin/env bash
    set -euo pipefail
    DOMAIN="{{ts_tailnet}}"
    if [[ -z "${DOMAIN}" ]]; then
      DOMAIN="$(tailscale status --json | jq -r '.MagicDNSSuffix')"
    fi
    URL="https://{{ts_hostname}}.${DOMAIN}/vnc.html?autoconnect=1&resize=remote"
    echo "Opening ${URL}"
    if command -v open >/dev/null 2>&1; then
      open "${URL}"
    elif command -v xdg-open >/dev/null 2>&1; then
      xdg-open "${URL}"
    else
      echo "Visit: ${URL}"
    fi

# Tail cloud-init bootstrap progress on VM providers (e.g. GCP)
logs-bootstrap:
    ssh "{{sandbox_user}}@{{ts_hostname}}" "sudo tail -n 100 -f /var/log/cloud-init-output.log"

# Encrypted off-cloud backup of /data via restic
backup:
    ./scripts/backup-state.sh

# Restore encrypted /data snapshot onto a freshly provisioned sandbox
restore snapshot="latest":
    ./scripts/restore-state.sh "{{snapshot}}"

# Validate shell scripts and Terraform/OpenTofu syntax locally
lint:
    bash -n provision/*.sh providers/fly/*.sh scripts/*.sh
    if command -v shellcheck >/dev/null 2>&1; then shellcheck provision/*.sh providers/fly/*.sh scripts/*.sh; fi
    if command -v tofu >/dev/null 2>&1; then tofu -chdir=providers/gcp fmt -check; fi

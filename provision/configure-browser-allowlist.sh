#!/usr/bin/env bash
# Configures Antigravity permissions & MDM governance plus Chrome Enterprise Policy:
#   1. User-level rules in ~/.gemini/config/config.json and ~/.gemini/antigravity-cli/settings.json
#      (written as SANDBOX_USER with mode 0600, never as root into user-writable directories).
#   2. Root-owned Antigravity MDM policy at /etc/antigravity/admin_settings.json (always written,
#      configured by default for autonomous Turbo + JS browsing while hardening plugins/features
#      and optionally enforcing strict actuationAllowedUrls).
#   3. Root-owned Chrome Enterprise Policy at /etc/opt/chrome/policies/managed/cloud-ai-browser.json
#      (disabling DoH so Chrome uses local dnsmasq, blocking metadata/file:///VNC URLs, extensions,
#      password manager, autofill, and Chrome Sync).
set -euo pipefail

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
ANTIGRAVITY_PERMISSION_PRESET="${ANTIGRAVITY_PERMISSION_PRESET:-turbo}"
BROWSER_JS_EXECUTION_POLICY="${BROWSER_JS_EXECUTION_POLICY:-not_enforced}"
ANTIGRAVITY_DISABLE_PLUGINS="${ANTIGRAVITY_DISABLE_PLUGINS:-false}"
ANTIGRAVITY_DISABLE_MARKETPLACE="${ANTIGRAVITY_DISABLE_MARKETPLACE:-true}"
ANTIGRAVITY_ENABLE_REMOTE_AGENTS="${ANTIGRAVITY_ENABLE_REMOTE_AGENTS:-false}"
BROWSER_ALLOWED_DOMAINS="${BROWSER_ALLOWED_DOMAINS:-}"
BROWSER_DENIED_DOMAINS="${BROWSER_DENIED_DOMAINS:-}"
BROWSER_DOWNLOAD_ALLOWED_DOMAINS="${BROWSER_DOWNLOAD_ALLOWED_DOMAINS:-}"
BROWSER_DENY_DOWNLOADS="${BROWSER_DENY_DOWNLOADS:-true}"
BROWSER_STRICT_ALLOWLIST="${BROWSER_STRICT_ALLOWLIST:-false}"
ENABLE_TOKEN_VAULT="${ENABLE_TOKEN_VAULT:-true}"
TOKEN_VAULT_PORT="${TOKEN_VAULT_PORT:-8888}"
TOKEN_VAULT_CA_BUNDLE="${TOKEN_VAULT_CA_BUNDLE:-/etc/antigravity/token-vault-ca-bundle.pem}"
ADMIN_SETTINGS_PATH="${ADMIN_SETTINGS_PATH:-/etc/antigravity/admin_settings.json}"
CHROME_POLICY_PATH="${CHROME_POLICY_PATH:-/etc/opt/chrome/policies/managed/cloud-ai-browser.json}"
SKIP_CHOWN="${SKIP_CHOWN:-false}"

log() {
  printf '[configure-browser-allowlist] %s\n' "$*"
}

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required to configure Antigravity browser policies." >&2
  exit 1
fi

case "${ANTIGRAVITY_PERMISSION_PRESET}" in
  turbo|default|request_review) ;;
  *)
    echo "Error: invalid ANTIGRAVITY_PERMISSION_PRESET '${ANTIGRAVITY_PERMISSION_PRESET}' (expected turbo, default, or request_review)." >&2
    exit 1
    ;;
esac

case "${BROWSER_JS_EXECUTION_POLICY}" in
  not_enforced|request_review|disabled) ;;
  *)
    echo "Error: invalid BROWSER_JS_EXECUTION_POLICY '${BROWSER_JS_EXECUTION_POLICY}' (expected not_enforced, request_review, or disabled)." >&2
    exit 1
    ;;
esac

to_bool() {
  if [[ "${1,,}" == "true" ]]; then
    printf 'true'
  else
    printf 'false'
  fi
}

if [[ -n "${GEMINI_DIR:-}" ]]; then
  TARGET_GEMINI_DIR="${GEMINI_DIR}"
else
  SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"
  TARGET_GEMINI_DIR="${SANDBOX_HOME}/.gemini"
fi

normalize_domain() {
  local raw="$1"
  local val="${raw}"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  val="${val,,}"
  val="${val#http://}"
  val="${val#https://}"
  val="${val%%/*}"
  val="${val%%\?*}"
  val="${val%%#*}"
  if [[ "${val}" != "*" ]]; then
    val="${val#\*.}"
  fi
  printf '%s' "${val}"
}

parse_domain_list() {
  local csv="$1"
  local item normalized
  local -a raw_items=()
  if [[ -z "${csv}" ]]; then
    return 0
  fi
  IFS=',' read -r -a raw_items <<< "${csv}"
  for item in "${raw_items[@]}"; do
    normalized="$(normalize_domain "${item}")"
    if [[ -n "${normalized}" ]]; then
      printf '%s\n' "${normalized}"
    fi
  done
}

# Domains that MUST NOT be auto-expanded to https://*.<domain>/* in strict MDM mode:
# - google.com (would expose mail.google.com, docs.google.com, drive.google.com, console.cloud.google.com)
# - multi-tenant shared hosting suffixes where arbitrary attackers control subdomains
is_no_wildcard_domain() {
  case "$1" in
    google.com|\
    googleapis.com|\
    appspot.com|\
    github.io|\
    githubusercontent.com|\
    pages.dev|\
    workers.dev|\
    vercel.app|\
    netlify.app|\
    amazonaws.com|\
    cloudfront.net|\
    azurewebsites.net|\
    herokuapp.com|\
    web.app|\
    firebaseapp.com)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

# Build rule lists (including baseline defense-in-depth denies for metadata, VNC, and sudo)
ALLOW_LINES=""
DENY_LINES=""
CHROME_BLOCK_LINES=""
ALLOWED_DOMAINS_COUNT=0
DOWNLOAD_ALLOWED_COUNT=0

# Baseline metadata & local control-plane denies (defense-in-depth alongside nftables)
for target in \
  "169.254.169.254" \
  "metadata.google.internal" \
  "metadata" \
  "[fd20:ce::254]" \
  "127.0.0.1:5901" \
  "localhost:5901" \
  "127.0.0.1:6080" \
  "localhost:6080"
do
  DENY_LINES+="execute_url(${target})"$'\n'
  DENY_LINES+="read_url(${target})"$'\n'
  CHROME_BLOCK_LINES+="${target}"$'\n'
done
CHROME_BLOCK_LINES+="file://*"$'\n'
DENY_LINES+="command(sudo)"$'\n'

while IFS= read -r domain; do
  [[ -z "${domain}" ]] && continue
  ALLOW_LINES+="execute_url(${domain})"$'\n'
  ALLOWED_DOMAINS_COUNT=$((ALLOWED_DOMAINS_COUNT + 1))
done < <(parse_domain_list "${BROWSER_ALLOWED_DOMAINS}")

while IFS= read -r domain; do
  [[ -z "${domain}" ]] && continue
  ALLOW_LINES+="download_url(${domain})"$'\n'
  DOWNLOAD_ALLOWED_COUNT=$((DOWNLOAD_ALLOWED_COUNT + 1))
done < <(parse_domain_list "${BROWSER_DOWNLOAD_ALLOWED_DOMAINS}")

while IFS= read -r domain; do
  [[ -z "${domain}" ]] && continue
  DENY_LINES+="execute_url(${domain})"$'\n'
  DENY_LINES+="read_url(${domain})"$'\n'
  CHROME_BLOCK_LINES+="${domain}"$'\n'
done < <(parse_domain_list "${BROWSER_DENIED_DOMAINS}")

if [[ "${BROWSER_DENY_DOWNLOADS,,}" == "true" ]]; then
  if [[ "${DOWNLOAD_ALLOWED_COUNT}" -gt 0 ]]; then
    log "Skipping blanket download_url(*) deny because BROWSER_DOWNLOAD_ALLOWED_DOMAINS is set (Deny overrides Allow; unlisted domains remain on Ask)."
  else
    DENY_LINES+="download_url(*)"$'\n'
  fi
fi

ALLOW_JSON="$(printf '%s' "${ALLOW_LINES}" | jq -c -R -s 'split("\n") | map(select(length > 0)) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')"
DENY_JSON="$(printf '%s' "${DENY_LINES}" | jq -c -R -s 'split("\n") | map(select(length > 0)) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')"
CHROME_BLOCK_JSON="$(printf '%s' "${CHROME_BLOCK_LINES}" | jq -c -R -s 'split("\n") | map(select(length > 0)) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')"

# Run user-config updates strictly as SANDBOX_USER (never as root inside user-writable directories)
run_as_sandbox() {
  if [[ "${SKIP_CHOWN}" == "true" ]] || [[ "${EUID}" -ne 0 ]]; then
    bash -euo pipefail -s -- "$@"
  else
    sudo -u "${SANDBOX_USER}" -H bash -euo pipefail -s -- "$@"
  fi
}

APP_CONFIG_FILE="${TARGET_GEMINI_DIR}/config/config.json"
CLI_SETTINGS_FILE="${TARGET_GEMINI_DIR}/antigravity-cli/settings.json"

# shellcheck disable=SC2016
APP_JQ_FILTER='
  def is_managed_allow: startswith("execute_url(") or startswith("download_url(");
  def is_managed_deny: startswith("execute_url(") or startswith("download_url(") or startswith("read_url(") or . == "command(sudo)";
  def dedup: reduce .[] as $x ([]; if index($x) then . else . + [$x] end);
  .userSettings = (.userSettings // {}) |
  .userSettings.globalPermissionGrants = (.userSettings.globalPermissionGrants // {}) |
  .userSettings.globalPermissionGrants.allow = (
    ((.userSettings.globalPermissionGrants.allow // []) | map(select(is_managed_allow | not)))
    + $allow_rules
    | dedup
  ) |
  .userSettings.globalPermissionGrants.deny = (
    ((.userSettings.globalPermissionGrants.deny // []) | map(select(is_managed_deny | not)))
    + $deny_rules
    | dedup
  )
'

# shellcheck disable=SC2016
CLI_JQ_FILTER='
  def is_managed_allow: startswith("execute_url(") or startswith("download_url(");
  def is_managed_deny: startswith("execute_url(") or startswith("download_url(") or startswith("read_url(") or . == "command(sudo)";
  def dedup: reduce .[] as $x ([]; if index($x) then . else . + [$x] end);
  .permissions = (.permissions // {}) |
  .permissions.allow = (
    ((.permissions.allow // []) | map(select(is_managed_allow | not)))
    + $allow_rules
    | dedup
  ) |
  .permissions.deny = (
    ((.permissions.deny // []) | map(select(is_managed_deny | not)))
    + $deny_rules
    | dedup
  )
'

run_as_sandbox "${APP_CONFIG_FILE}" "${CLI_SETTINGS_FILE}" "${ALLOW_JSON}" "${DENY_JSON}" "${APP_JQ_FILTER}" "${CLI_JQ_FILTER}" <<'EOF'
APP_CONFIG_FILE="$1"
CLI_SETTINGS_FILE="$2"
ALLOW_JSON="$3"
DENY_JSON="$4"
APP_JQ_FILTER="$5"
CLI_JQ_FILTER="$6"

merge_rules_into_file() {
  local target_file="$1"
  local jq_filter="$2"
  local tmp_file existing_json

  mkdir -p "$(dirname "${target_file}")"
  chmod 0700 "$(dirname "${target_file}")"

  if [[ -f "${target_file}" ]] && jq -e 'type == "object"' "${target_file}" >/dev/null 2>&1; then
    existing_json="$(cat "${target_file}")"
  else
    existing_json="{}"
  fi

  tmp_file="$(mktemp "${target_file}.tmp.XXXXXX")"
  printf '%s\n' "${existing_json}" \
    | jq --argjson allow_rules "${ALLOW_JSON}" --argjson deny_rules "${DENY_JSON}" "${jq_filter}" \
    > "${tmp_file}"
  chmod 0600 "${tmp_file}"
  mv "${tmp_file}" "${target_file}"
}

merge_rules_into_file "${APP_CONFIG_FILE}" "${APP_JQ_FILTER}"
merge_rules_into_file "${CLI_SETTINGS_FILE}" "${CLI_JQ_FILTER}"
EOF

log "Updated ${APP_CONFIG_FILE} and ${CLI_SETTINGS_FILE} (mode 0600, allow=${ALLOW_JSON}, deny=${DENY_JSON})."

# Helper to safely install a root-owned JSON policy file without following symlinks
install_root_policy() {
  local target_path="$1"
  local content="$2"
  local target_dir tmp_file

  target_dir="$(dirname "${target_path}")"
  if [[ -L "${target_dir}" ]] || [[ -L "${target_path}" ]]; then
    echo "Error: refusing to write policy through symlink: ${target_path}" >&2
    exit 1
  fi

  if [[ "${SKIP_CHOWN}" != "true" ]]; then
    install -d -m 0755 -o root -g root "${target_dir}"
  else
    mkdir -p "${target_dir}"
  fi

  tmp_file="$(mktemp "${target_path}.tmp.XXXXXX")"
  printf '%s\n' "${content}" > "${tmp_file}"

  if [[ "${SKIP_CHOWN}" != "true" ]]; then
    install -m 0644 -o root -g root "${tmp_file}" "${target_path}"
    rm -f "${tmp_file}"
  else
    mv "${tmp_file}" "${target_path}"
    chmod 0644 "${target_path}"
  fi
}

# Always write root-owned Antigravity MDM policy (/etc/antigravity/admin_settings.json)
# Default settings intentionally preserve Turbo + JS execution for long autonomous
# browsing sessions while locking down marketplace plugins and unused remote features.
DISABLE_PLUGINS_BOOL="$(to_bool "${ANTIGRAVITY_DISABLE_PLUGINS}")"
DISABLE_MARKETPLACE_BOOL="$(to_bool "${ANTIGRAVITY_DISABLE_MARKETPLACE}")"
ENABLE_REMOTE_AGENTS_BOOL="$(to_bool "${ANTIGRAVITY_ENABLE_REMOTE_AGENTS}")"

MDM_URLS_JSON="[]"
USE_STRICT_MDM="false"

if [[ "${BROWSER_STRICT_ALLOWLIST,,}" == "true" ]]; then
  if [[ "${ALLOWED_DOMAINS_COUNT}" -eq 0 ]]; then
    log "Warning: BROWSER_STRICT_ALLOWLIST=true has no effect when BROWSER_ALLOWED_DOMAINS is empty; omitting actuationAllowedUrls."
  else
    MDM_URLS_LINES=""
    while IFS= read -r domain; do
      [[ -z "${domain}" ]] && continue
      if [[ "${domain}" == "*" ]]; then
        log "Warning: Skipping '*' in strict MDM actuationAllowedUrls."
        continue
      fi
      case "${domain}" in
        localhost|localhost:*|127.0.0.1|127.0.0.1:*|"[::1]"|"[::1]:"*)
          MDM_URLS_LINES+="http://${domain}/*"$'\n'
          MDM_URLS_LINES+="https://${domain}/*"$'\n'
          ;;
        *)
          MDM_URLS_LINES+="https://${domain}/*"$'\n'
          if is_no_wildcard_domain "${domain}"; then
            log "Notice: Keeping '${domain}' exact-only in strict MDM (not adding '*.${domain}' to protect sensitive/multi-tenant subdomains)."
          else
            MDM_URLS_LINES+="https://*.${domain}/*"$'\n'
          fi
          ;;
      esac
    done < <(parse_domain_list "${BROWSER_ALLOWED_DOMAINS}")

    MDM_URLS_JSON="$(printf '%s' "${MDM_URLS_LINES}" | jq -c -R -s 'split("\n") | map(select(length > 0)) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')"
    if [[ "$(printf '%s' "${MDM_URLS_JSON}" | jq 'length')" -gt 0 ]]; then
      USE_STRICT_MDM="true"
    fi
  fi
fi

if [[ -f "${ADMIN_SETTINGS_PATH}" ]] && [[ ! -L "${ADMIN_SETTINGS_PATH}" ]] && jq -e 'type == "object"' "${ADMIN_SETTINGS_PATH}" >/dev/null 2>&1; then
  EXISTING_MDM="$(cat "${ADMIN_SETTINGS_PATH}")"
else
  EXISTING_MDM="{}"
fi

ENABLE_TOKEN_VAULT_BOOL="$(to_bool "${ENABLE_TOKEN_VAULT}")"
TOKEN_VAULT_PROXY_ADDR="http://127.0.0.1:${TOKEN_VAULT_PORT}"

# shellcheck disable=SC2016
NEW_MDM="$(printf '%s\n' "${EXISTING_MDM}" | jq \
  --arg preset "${ANTIGRAVITY_PERMISSION_PRESET}" \
  --arg js_policy "${BROWSER_JS_EXECUTION_POLICY}" \
  --argjson disable_plugins "${DISABLE_PLUGINS_BOOL}" \
  --argjson disable_marketplace "${DISABLE_MARKETPLACE_BOOL}" \
  --argjson enable_remote_agents "${ENABLE_REMOTE_AGENTS_BOOL}" \
  --argjson enable_token_vault "${ENABLE_TOKEN_VAULT_BOOL}" \
  --arg vault_proxy_addr "${TOKEN_VAULT_PROXY_ADDR}" \
  --arg vault_ca_bundle "${TOKEN_VAULT_CA_BUNDLE}" \
  --arg use_strict "${USE_STRICT_MDM}" \
  --argjson urls "${MDM_URLS_JSON}" '
    (if $enable_token_vault
     then .caCertPath = $vault_ca_bundle | .proxy = { "address": $vault_proxy_addr }
     else del(.caCertPath, .proxy)
     end) |
    .agentControls = (.agentControls // {}) |
    .agentControls.permissionPreset = $preset |
    .browserControls = (.browserControls // {}) |
    .browserControls.browserEnabled = true |
    .browserControls.javascriptExecutionPolicy = $js_policy |
    (if $use_strict == "true"
     then .browserControls.actuationAllowedUrls = $urls
     else del(.browserControls.actuationAllowedUrls)
     end) |
    .pluginControls = (.pluginControls // {}) |
    .pluginControls.pluginsDisabled = $disable_plugins |
    .pluginControls.marketplaceDisabled = $disable_marketplace |
    .featureControls = (.featureControls // {}) |
    .featureControls.remoteControlEnabled = true |
    .featureControls.remoteAgentsEnabled = $enable_remote_agents
  ')"

install_root_policy "${ADMIN_SETTINGS_PATH}" "${NEW_MDM}"
log "Wrote root-owned Antigravity MDM policy to ${ADMIN_SETTINGS_PATH} (preset=${ANTIGRAVITY_PERMISSION_PRESET}, js=${BROWSER_JS_EXECUTION_POLICY}, strict_allowlist=${USE_STRICT_MDM}, token_vault=${ENABLE_TOKEN_VAULT_BOOL})."

# Always write root-owned Chrome Enterprise Managed Policy
if [[ "${BROWSER_DENY_DOWNLOADS,,}" == "true" ]] && [[ "${DOWNLOAD_ALLOWED_COUNT}" -eq 0 ]]; then
  CHROME_DOWNLOAD_RESTRICTIONS=3
else
  CHROME_DOWNLOAD_RESTRICTIONS=2
fi

# shellcheck disable=SC2016
CHROME_POLICY_JSON="$(jq -n \
  --argjson url_blocklist "${CHROME_BLOCK_JSON}" \
  --argjson download_restrictions "${CHROME_DOWNLOAD_RESTRICTIONS}" \
  --argjson enable_token_vault "${ENABLE_TOKEN_VAULT_BOOL}" \
  --arg vault_proxy_addr "${TOKEN_VAULT_PROXY_ADDR}" '
  {
    URLBlocklist: $url_blocklist,
    DnsOverHttpsMode: "off",
    ExtensionInstallBlocklist: ["*"],
    PasswordManagerEnabled: false,
    AutofillAddressEnabled: false,
    AutofillCreditCardEnabled: false,
    SyncDisabled: true,
    SafeBrowsingProtectionLevel: 2,
    WebRtcIPHandling: "default_public_interface_only",
    DownloadRestrictions: $download_restrictions
  }
  + (if $enable_token_vault then {
      ProxyMode: "fixed_servers",
      ProxyServer: $vault_proxy_addr,
      ProxyBypassList: "localhost,127.0.0.1,[::1]",
      QuicAllowed: false
    } else {} end)
')"

install_root_policy "${CHROME_POLICY_PATH}" "${CHROME_POLICY_JSON}"
log "Wrote root-owned Chrome Enterprise Policy to ${CHROME_POLICY_PATH} (DnsOverHttpsMode=off, DownloadRestrictions=${CHROME_DOWNLOAD_RESTRICTIONS}, token_vault=${ENABLE_TOKEN_VAULT_BOOL})."

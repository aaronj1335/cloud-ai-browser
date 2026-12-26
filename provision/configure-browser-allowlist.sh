#!/usr/bin/env bash
# Configures Antigravity browser domain allowlist/denylist rules for both
# Antigravity App (~/.gemini/config/config.json) and Antigravity CLI
# (~/.gemini/antigravity-cli/settings.json), plus optional strict MDM
# enforcement (/etc/antigravity/admin_settings.json).
set -euo pipefail

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
BROWSER_ALLOWED_DOMAINS="${BROWSER_ALLOWED_DOMAINS:-}"
BROWSER_DENIED_DOMAINS="${BROWSER_DENIED_DOMAINS:-}"
BROWSER_DOWNLOAD_ALLOWED_DOMAINS="${BROWSER_DOWNLOAD_ALLOWED_DOMAINS:-}"
BROWSER_DENY_DOWNLOADS="${BROWSER_DENY_DOWNLOADS:-true}"
BROWSER_STRICT_ALLOWLIST="${BROWSER_STRICT_ALLOWLIST:-false}"
ADMIN_SETTINGS_PATH="${ADMIN_SETTINGS_PATH:-/etc/antigravity/admin_settings.json}"
SKIP_CHOWN="${SKIP_CHOWN:-false}"

log() {
  printf '[configure-browser-allowlist] %s\n' "$*"
}

if ! command -v jq >/dev/null 2>&1; then
  echo "Error: jq is required to configure Antigravity browser allowlists." >&2
  exit 1
fi

if [[ -n "${GEMINI_DIR:-}" ]]; then
  TARGET_GEMINI_DIR="${GEMINI_DIR}"
else
  SANDBOX_HOME="$(getent passwd "${SANDBOX_USER}" | cut -d: -f6)"
  TARGET_GEMINI_DIR="${SANDBOX_HOME}/.gemini"
fi

normalize_domain() {
  local raw="$1"
  local val="${raw}"
  # Trim leading/trailing whitespace
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  # Lowercase
  val="${val,,}"
  # Strip http:// or https:// scheme if provided
  val="${val#http://}"
  val="${val#https://}"
  # Strip path/query/fragment if provided
  val="${val%%/*}"
  val="${val%%\?*}"
  val="${val%%#*}"
  # Strip leading wildcard subdomain prefix (*.example.com -> example.com)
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

# Build rule lists
ALLOW_LINES=""
DENY_LINES=""
ALLOWED_DOMAINS_COUNT=0
DOWNLOAD_ALLOWED_COUNT=0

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

merge_rules_into_file() {
  local target_file="$1"
  local jq_filter="$2"
  local tmp_file existing_json

  mkdir -p "$(dirname "${target_file}")"

  if [[ -f "${target_file}" ]] && jq -e 'type == "object"' "${target_file}" >/dev/null 2>&1; then
    existing_json="$(cat "${target_file}")"
  else
    existing_json="{}"
  fi

  tmp_file="$(mktemp "${target_file}.tmp.XXXXXX")"
  printf '%s\n' "${existing_json}" \
    | jq --argjson allow_rules "${ALLOW_JSON}" --argjson deny_rules "${DENY_JSON}" "${jq_filter}" \
    > "${tmp_file}"
  mv "${tmp_file}" "${target_file}"
  chmod 0644 "${target_file}"
}

# Shared Antigravity App (+ CLI) global permission grants: ~/.gemini/config/config.json
APP_CONFIG_FILE="${TARGET_GEMINI_DIR}/config/config.json"
# shellcheck disable=SC2016
APP_JQ_FILTER='
  def is_browser_rule: startswith("execute_url(") or startswith("download_url(");
  def dedup: reduce .[] as $x ([]; if index($x) then . else . + [$x] end);
  .userSettings = (.userSettings // {}) |
  .userSettings.globalPermissionGrants = (.userSettings.globalPermissionGrants // {}) |
  .userSettings.globalPermissionGrants.allow = (
    ((.userSettings.globalPermissionGrants.allow // []) | map(select(is_browser_rule | not)))
    + $allow_rules
    | dedup
  ) |
  .userSettings.globalPermissionGrants.deny = (
    ((.userSettings.globalPermissionGrants.deny // []) | map(select(is_browser_rule | not)))
    + $deny_rules
    | dedup
  )
'
merge_rules_into_file "${APP_CONFIG_FILE}" "${APP_JQ_FILTER}"

# Antigravity CLI settings: ~/.gemini/antigravity-cli/settings.json
CLI_SETTINGS_FILE="${TARGET_GEMINI_DIR}/antigravity-cli/settings.json"
# shellcheck disable=SC2016
CLI_JQ_FILTER='
  def is_browser_rule: startswith("execute_url(") or startswith("download_url(");
  def dedup: reduce .[] as $x ([]; if index($x) then . else . + [$x] end);
  .permissions = (.permissions // {}) |
  .permissions.allow = (
    ((.permissions.allow // []) | map(select(is_browser_rule | not)))
    + $allow_rules
    | dedup
  ) |
  .permissions.deny = (
    ((.permissions.deny // []) | map(select(is_browser_rule | not)))
    + $deny_rules
    | dedup
  )
'
merge_rules_into_file "${CLI_SETTINGS_FILE}" "${CLI_JQ_FILTER}"

if [[ "${SKIP_CHOWN}" != "true" ]]; then
  chown -R "${SANDBOX_USER}:${SANDBOX_USER}" \
    "${TARGET_GEMINI_DIR}/config" \
    "${TARGET_GEMINI_DIR}/antigravity-cli"
fi

log "Updated ${APP_CONFIG_FILE} and ${CLI_SETTINGS_FILE} (allow=${ALLOW_JSON}, deny=${DENY_JSON})."

# Optional strict MDM enforcement via /etc/antigravity/admin_settings.json
if [[ "${BROWSER_STRICT_ALLOWLIST,,}" == "true" ]]; then
  if [[ "${ALLOWED_DOMAINS_COUNT}" -eq 0 ]]; then
    log "Warning: BROWSER_STRICT_ALLOWLIST=true has no effect when BROWSER_ALLOWED_DOMAINS is empty; skipping ${ADMIN_SETTINGS_PATH}."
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
          MDM_URLS_LINES+="https://*.${domain}/*"$'\n'
          ;;
      esac
    done < <(parse_domain_list "${BROWSER_ALLOWED_DOMAINS}")

    MDM_URLS_JSON="$(printf '%s' "${MDM_URLS_LINES}" | jq -c -R -s 'split("\n") | map(select(length > 0)) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end)')"

    if [[ "$(printf '%s' "${MDM_URLS_JSON}" | jq 'length')" -gt 0 ]]; then
      mkdir -p "$(dirname "${ADMIN_SETTINGS_PATH}")"
      if [[ -f "${ADMIN_SETTINGS_PATH}" ]] && jq -e 'type == "object"' "${ADMIN_SETTINGS_PATH}" >/dev/null 2>&1; then
        EXISTING_MDM="$(cat "${ADMIN_SETTINGS_PATH}")"
      else
        EXISTING_MDM="{}"
      fi
      TMP_MDM="$(mktemp "${ADMIN_SETTINGS_PATH}.tmp.XXXXXX")"
      # shellcheck disable=SC2016
      printf '%s\n' "${EXISTING_MDM}" \
        | jq --argjson urls "${MDM_URLS_JSON}" '
            .browserControls = (.browserControls // {}) |
            .browserControls.browserEnabled = (.browserControls.browserEnabled // true) |
            .browserControls.javascriptExecutionPolicy = (.browserControls.javascriptExecutionPolicy // "request_review") |
            .browserControls.actuationAllowedUrls = $urls
          ' > "${TMP_MDM}"
      if [[ "${SKIP_CHOWN}" != "true" ]]; then
        install -d -m 0755 -o root -g root "$(dirname "${ADMIN_SETTINGS_PATH}")"
        install -m 0644 -o root -g root "${TMP_MDM}" "${ADMIN_SETTINGS_PATH}"
        rm -f "${TMP_MDM}"
      else
        mv "${TMP_MDM}" "${ADMIN_SETTINGS_PATH}"
        chmod 0644 "${ADMIN_SETTINGS_PATH}"
      fi
      log "Wrote strict MDM browser policy to ${ADMIN_SETTINGS_PATH} (actuationAllowedUrls=${MDM_URLS_JSON})."
    fi
  fi
elif [[ -f "${ADMIN_SETTINGS_PATH}" ]] && jq -e '.browserControls.actuationAllowedUrls' "${ADMIN_SETTINGS_PATH}" >/dev/null 2>&1; then
  UPDATED_MDM="$(jq '
    del(.browserControls.actuationAllowedUrls) |
    if (.browserControls | keys | sort) == ["browserEnabled", "javascriptExecutionPolicy"]
       and .browserControls.browserEnabled == true
       and .browserControls.javascriptExecutionPolicy == "request_review"
    then del(.browserControls)
    elif (.browserControls | length) == 0
    then del(.browserControls)
    else .
    end
  ' "${ADMIN_SETTINGS_PATH}")"
  if [[ "${UPDATED_MDM}" == "{}" ]]; then
    rm -f "${ADMIN_SETTINGS_PATH}"
    log "Removed ${ADMIN_SETTINGS_PATH} (BROWSER_STRICT_ALLOWLIST=false)."
  else
    TMP_MDM="$(mktemp "${ADMIN_SETTINGS_PATH}.tmp.XXXXXX")"
    printf '%s\n' "${UPDATED_MDM}" > "${TMP_MDM}"
    if [[ "${SKIP_CHOWN}" != "true" ]]; then
      install -m 0644 -o root -g root "${TMP_MDM}" "${ADMIN_SETTINGS_PATH}"
      rm -f "${TMP_MDM}"
    else
      mv "${TMP_MDM}" "${ADMIN_SETTINGS_PATH}"
      chmod 0644 "${ADMIN_SETTINGS_PATH}"
    fi
    log "Removed actuationAllowedUrls from ${ADMIN_SETTINGS_PATH} (BROWSER_STRICT_ALLOWLIST=false)."
  fi
fi

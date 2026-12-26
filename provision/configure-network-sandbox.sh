#!/usr/bin/env bash
# Configures host-level network sandboxing (Option 3A+):
#   1. Local root-owned dnsmasq on 127.0.0.1:53 with stop-dns-rebind, journald query
#      audit logging, and NXDOMAIN sinkholing for DNS_BLOCKED_DOMAINS + BROWSER_DENIED_DOMAINS.
#   2. Root-owned nftables rules restricting the unprivileged SANDBOX_USER UID from
#      GCP metadata (169.254.0.0/16, fd20:ce::254), private networks, SSH/VNC ports,
#      direct external DNS (bypassing dnsmasq), and outbound SMTP.
set -euo pipefail

SANDBOX_USER="${SANDBOX_USER:-sandbox}"
BROWSER_DENIED_DOMAINS="${BROWSER_DENIED_DOMAINS:-}"
DNS_BLOCKED_DOMAINS="${DNS_BLOCKED_DOMAINS:-}"
VNC_PORT="${VNC_PORT:-5901}"
DNS_ONLY="false"

if [[ "${1:-}" == "--dns-only" ]]; then
  DNS_ONLY="true"
fi

log() {
  printf '[configure-network-sandbox] %s\n' "$*"
}

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0)" >&2
  exit 1
fi

normalize_dns_domain() {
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
  val="${val#\*.}"
  # Strip :port if provided in BROWSER_DENIED_DOMAINS
  val="${val%%:*}"
  # Skip empty, wildcards, localhost, or IPv4/IPv6 literals
  if [[ -z "${val}" ]] || [[ "${val}" == "*" ]] || [[ "${val}" == "localhost" ]]; then
    return 0
  fi
  if [[ "${val}" =~ ^[0-9.]+$ ]] || [[ "${val}" == \[* ]]; then
    return 0
  fi
  if [[ "${val}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
    printf '%s\n' "${val}"
  fi
}

configure_dnsmasq() {
  log "Configuring local root-owned dnsmasq (stop-dns-rebind + query audit log)..."

  # Ensure GCP metadata hostname resolves locally for root / OS Login / guest-agent
  if ! grep -qE '[[:space:]]metadata\.google\.internal([[:space:]]|$)' /etc/hosts; then
    printf '169.254.169.254 metadata.google.internal metadata\n' >> /etc/hosts
  fi

  install -d -m 0755 -o root -g root /etc/dnsmasq.d

  cat > /etc/dnsmasq.d/cloud-ai-browser.conf <<'EOF'
# Managed by cloud-ai-browser: local filtering & audit-logging DNS resolver.
bind-interfaces
listen-address=127.0.0.1
port=53
no-resolv
no-poll
domain-needed
bogus-priv
cache-size=1000

# Forward normal lookups to GCP's link-local metadata DNS server
server=169.254.169.254

# Block DNS rebinding attacks (reject public domains resolving to RFC1918/loopback/link-local)
stop-dns-rebind
# Allow GCP internal names (e.g. metadata.google.internal) for root/guest-agent;
# nftables blocks SANDBOX_USER from reaching 169.254.0.0/16 at the packet layer.
rebind-domain-ok=/google.internal/
server=/google.internal/169.254.169.254

# Log every DNS query to systemd-journald (root/adm readable via `just logs-dns`)
log-queries
EOF
  chmod 0644 /etc/dnsmasq.d/cloud-ai-browser.conf

  # Build deduplicated NXDOMAIN blocklist from DNS_BLOCKED_DOMAINS + BROWSER_DENIED_DOMAINS
  local combined_csv="${DNS_BLOCKED_DOMAINS},${BROWSER_DENIED_DOMAINS}"
  local tmp_blocklist
  tmp_blocklist="$(mktemp /etc/dnsmasq.d/cloud-ai-browser-blocklist.conf.XXXXXX)"
  {
    echo "# Managed by cloud-ai-browser: NXDOMAIN blocklist (DNS_BLOCKED_DOMAINS + BROWSER_DENIED_DOMAINS)"
    local -a raw_items=()
    local item domain
    IFS=',' read -r -a raw_items <<< "${combined_csv}"
    for item in "${raw_items[@]}"; do
      domain="$(normalize_dns_domain "${item}")"
      if [[ -n "${domain}" ]]; then
        printf 'address=/%s/\n' "${domain}"
      fi
    done | sort -u
  } > "${tmp_blocklist}"

  install -m 0644 -o root -g root "${tmp_blocklist}" /etc/dnsmasq.d/cloud-ai-browser-blocklist.conf
  rm -f "${tmp_blocklist}"

  # Validate dnsmasq syntax before switching resolvers
  dnsmasq --test

  if [[ "${DNS_ONLY}" == "false" ]]; then
    # Disable systemd-resolved so nsswitch falls through to /etc/resolv.conf (127.0.0.1 -> dnsmasq)
    if systemctl is-active --quiet systemd-resolved 2>/dev/null || systemctl is-enabled --quiet systemd-resolved 2>/dev/null; then
      systemctl disable --now systemd-resolved 2>/dev/null || true
    fi

    # Replace /etc/resolv.conf symlink with a static root-owned file pointing to local dnsmasq
    rm -f /etc/resolv.conf
    cat > /etc/resolv.conf <<'EOF'
# Managed by cloud-ai-browser (local root-owned dnsmasq)
nameserver 127.0.0.1
options edns0
EOF
    chmod 0644 /etc/resolv.conf
    chown root:root /etc/resolv.conf
  fi

  systemctl enable dnsmasq
  systemctl restart dnsmasq

  if ! getent ahostsv4 google.com >/dev/null 2>&1; then
    log "Warning: DNS self-check for google.com failed; inspect 'journalctl -u dnsmasq'."
  else
    log "dnsmasq active and resolving via 127.0.0.1:53."
  fi
}

configure_nftables() {
  local sandbox_uid
  sandbox_uid="$(id -u "${SANDBOX_USER}")"
  log "Configuring root-owned nftables rules for UID ${sandbox_uid} (${SANDBOX_USER})..."

  local tmp_nft
  tmp_nft="$(mktemp /etc/nftables.conf.XXXXXX)"
  cat > "${tmp_nft}" <<EOF
#!/usr/sbin/nft -f
flush ruleset

table inet cloud_ai_browser {
  chain output {
    type filter hook output priority 0; policy accept;

    # Only restrict the unprivileged sandbox runtime UID; keep root, sshd,
    # dnsmasq, google-guest-agent, and OS Login admin accounts unaffected.
    meta skuid != ${sandbox_uid} accept

    ct state established,related accept

    # Block GCP Metadata Server and IPv6 link-local completely for sandbox
    ip daddr 169.254.0.0/16 counter drop
    ip6 daddr { fe80::/10, fd20:ce::254 } counter drop

    # Defense-in-depth: block RFC 1918, CGNAT, and IPv6 ULA private ranges
    ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 } counter drop
    ip6 daddr fc00::/7 counter drop

    # Block sandbox from connecting to SSH, on-demand VNC, or legacy noVNC ports
    tcp dport { 22, ${VNC_PORT}, 6080 } counter drop

    # Force all sandbox DNS strictly through local root-owned dnsmasq (127.0.0.1:53)
    oifname "lo" ip daddr 127.0.0.1 tcp dport 53 accept
    oifname "lo" ip daddr 127.0.0.1 udp dport 53 accept
    tcp dport 53 counter drop
    udp dport 53 counter drop

    # Block outbound mail submission/relay ports
    tcp dport { 25, 465, 587 } counter drop
  }
}
EOF

  nft -c -f "${tmp_nft}"
  install -m 0644 -o root -g root "${tmp_nft}" /etc/nftables.conf
  rm -f "${tmp_nft}"

  nft -f /etc/nftables.conf
  systemctl enable --now nftables
  log "nftables rules validated, loaded, and enabled."
}

configure_dnsmasq
if [[ "${DNS_ONLY}" == "false" ]]; then
  configure_nftables
fi

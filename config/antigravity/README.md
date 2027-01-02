# Antigravity Configuration & Guardrails

Keep your Antigravity customizations (skills, rules, and browser/DNS policies) version-controlled here so they travel with your sandbox across VM rebuilds.

## Intentional Defaults: Autonomous Turbo Mode & JavaScript Execution

This sandbox is built for **long-running, autonomous browsing sessions** over Antigravity Remote Control. By default, [`provision/configure-browser-allowlist.sh`](../../provision/configure-browser-allowlist.sh) writes a root-owned MDM policy to `/etc/antigravity/admin_settings.json` with:

- **`agentControls.permissionPreset = "turbo"`** — allows autonomous multi-step execution without stalling on approval prompts.
- **`browserControls.javascriptExecutionPolicy = "not_enforced"`** — allows in-page JavaScript execution during autonomous browsing.
- **`pluginControls.marketplaceDisabled = true`** — blocks drive-by marketplace plugin installs while allowing local/built-in plugins.
- **`featureControls.remoteControlEnabled = true`, `remoteAgentsEnabled = false`** — keeps Remote Control active while disabling unused remote-agent handoff.

Because Turbo mode disables Antigravity's in-app Terminal Sandbox and `sandbox` can write to `~/.gemini/*`, **hard security boundaries are enforced outside `sandbox` by `root` and GCP** (no `sudo` for `sandbox`, root-owned `/etc/antigravity/admin_settings.json`, root-owned Chrome Enterprise policies, dedicated isolated VPC + egress firewall, `nftables` blocking `169.254.0.0/16`, and `dnsmasq` with `stop-dns-rebind` + query audit logging).

## Domain Controls (Antigravity + Chrome + `dnsmasq`)

Configure optional allowlists/denylists in `.env` before `just up`, or push updates anytime to a running VM with `just sync-allowlist`:

```bash
ANTIGRAVITY_PERMISSION_PRESET="turbo"
BROWSER_JS_EXECUTION_POLICY="not_enforced"
ANTIGRAVITY_DISABLE_PLUGINS="false"
ANTIGRAVITY_DISABLE_MARKETPLACE="true"

BROWSER_ALLOWED_DOMAINS=""
BROWSER_DENIED_DOMAINS="mail.google.com,drive.google.com,console.cloud.google.com"
DNS_BLOCKED_DOMAINS="oastify.com,interact.sh,burpcollaborator.net"
BROWSER_DOWNLOAD_ALLOWED_DOMAINS=""
BROWSER_DENY_DOWNLOADS="true"
BROWSER_STRICT_ALLOWLIST="false"
```

During provisioning and `just sync-allowlist`:

1. **`/etc/antigravity/admin_settings.json`** *(root-owned, always written)* — enforces `agentControls`, `browserControls`, `pluginControls`, `featureControls`, `proxy.address` + `caCertPath` (when `ENABLE_TOKEN_VAULT="true"`, routing OAuth/API calls through the isolated `agy-vault` forward proxy), and (when `BROWSER_STRICT_ALLOWLIST="true"`) hard-enforces `actuationAllowedUrls`.
2. **`/etc/opt/chrome/policies/managed/cloud-ai-browser.json`** *(root-owned, always written)* — disables Chrome DoH (`DnsOverHttpsMode: "off"` so Chrome routes through local `dnsmasq`), pins `ProxyMode: "fixed_servers"` and `QuicAllowed: false` when `ENABLE_TOKEN_VAULT="true"`, and blocks `169.254.169.254`, `metadata.google.internal`, `file://*`, VNC loopback ports, `BROWSER_DENIED_DOMAINS`, extensions, password manager, autofill, and Chrome Sync.
3. **`/etc/dnsmasq.d/cloud-ai-browser-blocklist.conf`** *(root-owned)* — returns NXDOMAIN for every domain in `DNS_BLOCKED_DOMAINS` and `BROWSER_DENIED_DOMAINS` across *all* processes on the VM (browser, Antigravity, `curl`, Node, Python).
4. **`~/.gemini/config/config.json` & `~/.gemini/antigravity-cli/settings.json`** *(mode `0600`, written as `sandbox`)* — sets `execute_url(...)`, `read_url(...)`, `download_url(...)`, and baseline denies for metadata endpoints, VNC ports, and `command(sudo)`.

### Matching Rules & Guardrails

- **Sensitive & multi-tenant subdomain protection:** In `BROWSER_STRICT_ALLOWLIST="true"` mode, `google.com` and shared hosting suffixes (`github.io`, `vercel.app`, `pages.dev`, `googleapis.com`, `amazonaws.com`, `cloudfront.net`, etc.) are kept **exact-only** (`https://<domain>/*`) and are never auto-expanded to `https://*.<domain>/*`. Sensitive Google properties (`mail.google.com`, `docs.google.com`, `drive.google.com`, `console.cloud.google.com`) must always be listed explicitly.
- **Localhost ports:** Loopback entries (`localhost:3000`, `127.0.0.1:8080`) are isolated per port.
- **Downloads:** `BROWSER_DENY_DOWNLOADS="true"` (default) adds `download_url(*)` to the deny list and sets Chrome `DownloadRestrictions: 3` whenever `BROWSER_DOWNLOAD_ALLOWED_DOMAINS` is empty.
- **Stricter non-Turbo profiles:** If you want human-in-the-loop approvals instead of autonomous Turbo runs, set `ANTIGRAVITY_PERMISSION_PRESET="request_review"`, `BROWSER_JS_EXECUTION_POLICY="request_review"` (or `"disabled"`), and `BROWSER_STRICT_ALLOWLIST="true"` with an explicit `BROWSER_ALLOWED_DOMAINS`, then run `just sync-allowlist`.

## Adding Custom Skills or Rules

Place reusable skills under `config/antigravity/skills/<skill-name>/SKILL.md` and copy or symlink them into `~sandbox/.gemini/skills/` on the sandbox.

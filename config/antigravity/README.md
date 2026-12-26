# Antigravity Configuration & Guardrails

Keep your Antigravity customizations (skills, rules, and browser permissions) version-controlled here so they travel with your sandbox across VM rebuilds.

## Automated Browser Domain Allowlist (Recommended)

Because this sandbox holds authenticated sessions, always restrict which domains the browser subagent is allowed to visit. You can configure these rules automatically via `.env` before running `just up`, or push updates anytime to a running VM with `just sync-allowlist`:

```bash
BROWSER_ALLOWED_DOMAINS="github.com,docs.python.org,localhost:3000"
BROWSER_DENIED_DOMAINS=""
BROWSER_DOWNLOAD_ALLOWED_DOMAINS=""
BROWSER_DENY_DOWNLOADS="true"
BROWSER_STRICT_ALLOWLIST="false"
```

During provisioning (and whenever you run `just sync-allowlist`), `provision/configure-browser-allowlist.sh` writes matching `execute_url(...)` and `download_url(...)` rules to:

- **`~/.gemini/config/config.json`** (`userSettings.globalPermissionGrants`) — read by **Antigravity App** and shared with `agy` CLI.
- **`~/.gemini/antigravity-cli/settings.json`** (`permissions`) — read by **Antigravity CLI (`agy`)**.
- **`/etc/antigravity/admin_settings.json`** *(optional, only when `BROWSER_STRICT_ALLOWLIST="true"`)* — root-owned MDM policy (`browserControls.actuationAllowedUrls`) that hard-blocks all domains outside `BROWSER_ALLOWED_DOMAINS` so they cannot be approved interactively.

### Matching Rules & Guardrails

- **Subdomains:** An entry like `example.com` matches `example.com` and regular subdomains (such as `docs.example.com`).
- **Sensitive Google subdomains:** Properties like `mail.google.com`, `docs.google.com`, `drive.google.com`, `calendar.google.com`, and `console.cloud.google.com` always require their own explicit entry (`google.com` does not cover them).
- **Localhost ports:** Loopback entries (`localhost:3000`, `127.0.0.1:8080`) are isolated per port.
- **Unlisted domains:** With `BROWSER_STRICT_ALLOWLIST="false"` (default), any domain not listed in `BROWSER_ALLOWED_DOMAINS` falls back to **Ask** so you can approve or deny it interactively from Antigravity Web or Mobile.
- **Downloads:** `BROWSER_DENY_DOWNLOADS="true"` (default) adds `download_url(*)` to the deny list whenever `BROWSER_DOWNLOAD_ALLOWED_DOMAINS` is empty.
- **JavaScript in Chrome DevTools MCP (`/browser`):** Keep **Browser Javascript Execution Policy** set to **Request Review** (or **Disabled** if you don't need `evaluate_script`).

You can also view or edit the rules manually at any time in **Antigravity App → Settings → Browser → Browser Actuation Rules** (or `/permissions` in `agy` CLI).

## Adding Custom Skills or Rules

Place reusable skills under `config/antigravity/skills/<skill-name>/SKILL.md` and symlink them into `~/.gemini/skills/` on the sandbox.

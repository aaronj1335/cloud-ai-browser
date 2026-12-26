# Antigravity Configuration & Guardrails

Keep your Antigravity customizations (skills, rules, and browser permissions) version-controlled here so they travel with your sandbox whenever you swap cloud providers.

## Recommended Browser Guardrails

Because this sandbox holds authenticated sessions, always restrict which domains the browser subagent is allowed to visit:

1. Open **Antigravity App → Settings → Browser → Browser Actuation Rules** (or run `/permissions` in `agy` CLI).
2. Under **Execute URLs**, allowlist only the specific domains you intend to automate (plus any SSO/OAuth login domains they redirect through) and set the fallback rule to **Ask** or **Deny**.
3. Under **Download files**, deny all domains unless a workflow specifically requires file downloads.
4. When using `agy` CLI + Chrome DevTools MCP (`/browser`), keep **Browser Javascript Execution Policy** set to **Request Review** (or **Disabled** if you don't need `evaluate_script`).

## Adding Custom Skills or Rules

Place reusable skills under `config/antigravity/skills/<skill-name>/SKILL.md` and symlink them into `~/.gemini/skills/` on the sandbox.

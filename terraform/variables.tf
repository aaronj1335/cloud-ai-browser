variable "gcp_project_id" {
  description = "Google Cloud project ID"
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.gcp_project_id))
    error_message = "gcp_project_id must be a valid Google Cloud project ID."
  }
}

variable "gcp_region" {
  description = "Google Cloud region"
  type        = string
  default     = "us-west1"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+$", var.gcp_region))
    error_message = "gcp_region must be a valid GCP region (e.g. us-west1)."
  }
}

variable "gcp_zone" {
  description = "Google Cloud zone"
  type        = string
  default     = "us-west1-a"

  validation {
    condition     = can(regex("^[a-z]+-[a-z]+[0-9]+-[a-z]$", var.gcp_zone))
    error_message = "gcp_zone must be a valid GCP zone (e.g. us-west1-a)."
  }
}

variable "instance_name" {
  description = "Compute Engine instance, VPC prefix, and firewall tag name"
  type        = string
  default     = "cloud-ai-browser"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,38}[a-z0-9]$", var.instance_name))
    error_message = "instance_name must be lowercase alphanumeric with hyphens (3-40 chars)."
  }
}

variable "machine_type" {
  description = "GCE machine type (e2-standard-2 = 2 vCPU / 8 GB RAM; e2-medium = 2 vCPU / 4 GB RAM)"
  type        = string
  default     = "e2-standard-2"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]+$", var.machine_type))
    error_message = "machine_type must be a valid GCE machine type name."
  }
}

variable "subnet_cidr" {
  description = "IPv4 CIDR range for the dedicated isolated sandbox subnet"
  type        = string
  default     = "10.200.0.0/24"

  validation {
    condition     = can(cidrhost(var.subnet_cidr, 0))
    error_message = "subnet_cidr must be a valid IPv4 CIDR block."
  }
}

variable "extra_egress_tcp_ports" {
  description = "Optional extra outbound TCP ports to allow in addition to 80 and 443"
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for p in var.extra_egress_tcp_ports : can(regex("^[0-9]+(-[0-9]+)?$", p))])
    error_message = "extra_egress_tcp_ports entries must be port numbers or ranges (e.g. 8443 or 8000-8080)."
  }
}

variable "boot_disk_size_gb" {
  description = "OS boot disk size in GB"
  type        = number
  default     = 30
}

variable "data_disk_size_gb" {
  description = "Persistent /data disk size in GB (browser profiles & Antigravity state)"
  type        = number
  default     = 20
}

variable "data_disk_snapshot" {
  description = "Optional GCP Persistent Disk snapshot name or self_link to seed the /data disk"
  type        = string
  default     = ""
}

variable "enable_snapshot_schedule" {
  description = "Attach an automated daily regional GCP snapshot schedule to the /data persistent disk"
  type        = bool
  default     = true
}

variable "snapshot_start_time" {
  description = "UTC start hour (HH:00) for daily GCP Persistent Disk snapshots"
  type        = string
  default     = "08:00"

  validation {
    condition     = can(regex("^([01][0-9]|2[0-3]):00$", var.snapshot_start_time))
    error_message = "snapshot_start_time must be in HH:00 UTC format (00:00 through 23:00)."
  }
}

variable "snapshot_retention_days" {
  description = "Number of days to retain automated GCP Persistent Disk snapshots"
  type        = number
  default     = 14

  validation {
    condition     = var.snapshot_retention_days >= 1 && var.snapshot_retention_days <= 365
    error_message = "snapshot_retention_days must be between 1 and 365."
  }
}

variable "enable_oslogin" {
  description = "Use GCP OS Login IAM identities for admin SSH (separates admin SSH from the unprivileged sandbox user)"
  type        = bool
  default     = true
}

variable "enable_oslogin_2fa" {
  description = "Require Google 2-Step Verification on OS Login SSH sessions"
  type        = bool
  default     = false
}

variable "repo_url" {
  description = "Git repository URL cloned by cloud-init to run provision scripts"
  type        = string
  default     = "https://github.com/aaronj1335/cloud-ai-browser.git"

  validation {
    condition     = can(regex("^https://[a-zA-Z0-9._/-]+$", var.repo_url))
    error_message = "repo_url must be an HTTPS URL without shell metacharacters."
  }
}

variable "repo_ref" {
  description = "Optional Git commit SHA or tag to pin during cloud-init bootstrap (recommended for supply-chain integrity)"
  type        = string
  default     = ""

  validation {
    condition     = var.repo_ref == "" || can(regex("^[a-zA-Z0-9._/-]{1,128}$", var.repo_ref))
    error_message = "repo_ref must be a valid Git commit SHA, tag, or branch name without shell metacharacters."
  }
}

variable "sandbox_user" {
  description = "Unprivileged non-root Linux user inside the VM (no sudo, no SSH login)"
  type        = string
  default     = "sandbox"

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]{0,31}$", var.sandbox_user)) && var.sandbox_user != "root"
    error_message = "sandbox_user must be a valid non-root Linux username."
  }
}

variable "screen_resolution" {
  description = "Virtual desktop resolution (WxHxDepth)"
  type        = string
  default     = "1440x900x24"

  validation {
    condition     = can(regex("^[0-9]{3,4}x[0-9]{3,4}x(16|24|32)$", var.screen_resolution))
    error_message = "screen_resolution must match WxHxDepth (e.g. 1440x900x24)."
  }
}

variable "chrome_password_store" {
  description = "Optional Chrome --password-store flag (leave empty for default)"
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "basic", "gnome-libsecret", "kwallet", "kwallet5", "detect"], var.chrome_password_store)
    error_message = "chrome_password_store must be empty or one of: basic, gnome-libsecret, kwallet, kwallet5, detect."
  }
}

variable "enable_chrome_service" {
  description = "Auto-start standalone Google Chrome on boot (leave false when using Antigravity App's built-in browser)"
  type        = bool
  default     = false
}

variable "antigravity_permission_preset" {
  description = "MDM ceiling for Antigravity permissionPreset in /etc/antigravity/admin_settings.json (turbo, default, or request_review)"
  type        = string
  default     = "turbo"

  validation {
    condition     = contains(["turbo", "default", "request_review"], var.antigravity_permission_preset)
    error_message = "antigravity_permission_preset must be one of: turbo, default, request_review."
  }
}

variable "browser_js_execution_policy" {
  description = "MDM browserControls.javascriptExecutionPolicy (not_enforced allows autonomous JS; request_review or disabled restricts it)"
  type        = string
  default     = "not_enforced"

  validation {
    condition     = contains(["not_enforced", "request_review", "disabled"], var.browser_js_execution_policy)
    error_message = "browser_js_execution_policy must be one of: not_enforced, request_review, disabled."
  }
}

variable "antigravity_disable_plugins" {
  description = "Disable all non-builtin Antigravity plugins via MDM admin_settings.json"
  type        = bool
  default     = false
}

variable "antigravity_disable_marketplace" {
  description = "Disable Antigravity plugin marketplace installs via MDM admin_settings.json"
  type        = bool
  default     = true
}

variable "browser_allowed_domains" {
  description = "Comma-separated domains the Antigravity browser agent may visit without prompting"
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-zA-Z0-9.,:*_/: \\[\\]-]*$", var.browser_allowed_domains))
    error_message = "browser_allowed_domains contains disallowed characters."
  }
}

variable "browser_denied_domains" {
  description = "Comma-separated domains blocked across Antigravity rules, Chrome managed policy, and dnsmasq"
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-zA-Z0-9.,:*_/: \\[\\]-]*$", var.browser_denied_domains))
    error_message = "browser_denied_domains contains disallowed characters."
  }
}

variable "dns_blocked_domains" {
  description = "Optional comma-separated extra domains to sinkhole (NXDOMAIN) in local root-owned dnsmasq"
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-zA-Z0-9.,_ -]*$", var.dns_blocked_domains))
    error_message = "dns_blocked_domains must be a comma-separated list of domain names."
  }
}

variable "browser_download_allowed_domains" {
  description = "Comma-separated domains the Antigravity browser agent may download files from"
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-zA-Z0-9.,:*_/: \\[\\]-]*$", var.browser_download_allowed_domains))
    error_message = "browser_download_allowed_domains contains disallowed characters."
  }
}

variable "browser_deny_downloads" {
  description = "Deny all browser file downloads when browser_download_allowed_domains is empty"
  type        = bool
  default     = true
}

variable "browser_strict_allowlist" {
  description = "Also enforce browser_allowed_domains via root-owned /etc/antigravity/admin_settings.json (hard-blocks other domains)"
  type        = bool
  default     = false
}

variable "enable_token_vault" {
  description = "Isolate real Google OAuth tokens in a separate agy-vault UID forward proxy (prevents token exfiltration and neutralizes cloud-platform GCP scope)"
  type        = bool
  default     = true
}

variable "token_vault_port" {
  description = "Local loopback TCP port for the Token-Vault Forward Proxy (127.0.0.1:<port>)"
  type        = number
  default     = 8888

  validation {
    condition     = var.token_vault_port >= 1024 && var.token_vault_port <= 65535 && !contains([5901, 6080], var.token_vault_port)
    error_message = "token_vault_port must be between 1024 and 65535 and must not conflict with VNC ports (5901, 6080)."
  }
}

variable "token_vault_extra_allowed_hosts" {
  description = "Optional comma-separated extra hostnames or host/path rules allowed to receive vaulted OAuth tokens (e.g. businessaicode.googleapis.com)"
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^[a-zA-Z0-9.,*/_ -]*$", var.token_vault_extra_allowed_hosts))
    error_message = "token_vault_extra_allowed_hosts contains disallowed characters."
  }
}

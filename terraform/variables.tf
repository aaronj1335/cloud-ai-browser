variable "gcp_project_id" {
  description = "Google Cloud project ID"
  type        = string
}

variable "gcp_region" {
  description = "Google Cloud region"
  type        = string
  default     = "us-west1"
}

variable "gcp_zone" {
  description = "Google Cloud zone"
  type        = string
  default     = "us-west1-a"
}

variable "instance_name" {
  description = "Compute Engine instance and firewall tag name"
  type        = string
  default     = "cloud-ai-browser"
}

variable "machine_type" {
  description = "GCE machine type (e2-standard-2 = 2 vCPU / 8 GB RAM; e2-medium = 2 vCPU / 4 GB RAM)"
  type        = string
  default     = "e2-standard-2"
}

variable "network" {
  description = "VPC network name"
  type        = string
  default     = "default"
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

variable "repo_url" {
  description = "Git repository URL cloned by cloud-init to run provision scripts"
  type        = string
  default     = "https://github.com/aaronj1335/cloud-ai-browser.git"
}

variable "sandbox_user" {
  description = "Non-root Linux user inside the VM"
  type        = string
  default     = "sandbox"
}

variable "screen_resolution" {
  description = "Virtual desktop resolution (WxHxDepth)"
  type        = string
  default     = "1440x900x24"
}

variable "chrome_password_store" {
  description = "Optional Chrome --password-store flag (e.g. 'basic' for portable encrypted profile backups)"
  type        = string
  default     = ""
}

variable "browser_allowed_domains" {
  description = "Comma-separated domains the Antigravity browser agent may visit without prompting"
  type        = string
  default     = ""
}

variable "browser_denied_domains" {
  description = "Comma-separated domains the Antigravity browser agent must never visit"
  type        = string
  default     = ""
}

variable "browser_download_allowed_domains" {
  description = "Comma-separated domains the Antigravity browser agent may download files from"
  type        = string
  default     = ""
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

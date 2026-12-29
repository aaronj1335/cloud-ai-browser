terraform {
  required_version = ">= 1.6.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  project = var.gcp_project_id
  region  = var.gcp_region
  zone    = var.gcp_zone
}

# Dedicated isolated VPC with zero shared workloads or default-allow-internal rules.
resource "google_compute_network" "sandbox" {
  name                    = "${var.instance_name}-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "sandbox" {
  name                     = "${var.instance_name}-subnet"
  ip_cidr_range            = var.subnet_cidr
  region                   = var.gcp_region
  network                  = google_compute_network.sandbox.id
  private_ip_google_access = false
}

# Dedicated persistent data disk mounted at /data so browser profiles and
# Antigravity state survive boot-disk rebuilds or OS upgrades.
resource "google_compute_disk" "data" {
  name     = "${var.instance_name}-data"
  type     = "pd-balanced"
  zone     = var.gcp_zone
  size     = var.data_disk_size_gb
  snapshot = var.data_disk_snapshot != "" ? var.data_disk_snapshot : null

  lifecycle {
    prevent_destroy = false
    # Restoring via `just restore` recreates this disk from a GCP snapshot;
    # ignore snapshot drift so later `tofu apply` runs do not wipe restored state.
    ignore_changes = [snapshot]
  }
}

# Automated daily regional GCP Persistent Disk snapshots (zero credentials on VM).
resource "google_compute_resource_policy" "data_snapshots" {
  count  = var.enable_snapshot_schedule ? 1 : 0
  name   = "${var.instance_name}-data-snapshots"
  region = var.gcp_region

  snapshot_schedule_policy {
    schedule {
      daily_schedule {
        days_in_cycle = 1
        start_time    = var.snapshot_start_time
      }
    }

    retention_policy {
      max_retention_days    = var.snapshot_retention_days
      on_source_disk_delete = "KEEP_AUTO_SNAPSHOTS"
    }

    snapshot_properties {
      storage_locations = [var.gcp_region]
      guest_flush       = false
      labels = {
        managed-by = "cloud-ai-browser"
        disk       = "${var.instance_name}-data"
      }
    }
  }
}

resource "google_compute_disk_resource_policy_attachment" "data_snapshots" {
  count = var.enable_snapshot_schedule ? 1 : 0
  name  = google_compute_resource_policy.data_snapshots[0].name
  disk  = google_compute_disk.data.name
  zone  = var.gcp_zone
}

# Allow SSH strictly from Google Cloud's Identity-Aware Proxy (IAP) TCP
# forwarding range (35.235.240.0/20). All admin access (SSH and on-demand
# VNC forwarding) flows through `gcloud compute ssh --tunnel-through-iap`
# with zero VPN or network-stack changes on client devices.
resource "google_compute_firewall" "allow_iap_ssh" {
  name          = "${var.instance_name}-allow-iap-ssh"
  network       = google_compute_network.sandbox.id
  direction     = "INGRESS"
  priority      = 90
  target_tags   = [var.instance_name]
  source_ranges = ["35.235.240.0/20"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Explicitly block all other inbound traffic to this VM.
resource "google_compute_firewall" "deny_all_ingress" {
  name          = "${var.instance_name}-deny-ingress"
  network       = google_compute_network.sandbox.id
  direction     = "INGRESS"
  priority      = 100
  target_tags   = [var.instance_name]
  source_ranges = ["0.0.0.0/0"]

  deny {
    protocol = "all"
  }
}

# Block all outbound traffic to RFC 1918 and CGNAT private ranges (defense against
# lateral movement; GCP metadata server 169.254.169.254 is blocked on-host via nftables).
resource "google_compute_firewall" "deny_egress_private" {
  name               = "${var.instance_name}-deny-egress-private"
  network            = google_compute_network.sandbox.id
  direction          = "EGRESS"
  priority           = 100
  target_tags        = [var.instance_name]
  destination_ranges = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"]

  deny {
    protocol = "all"
  }
}

# Allow outbound open-internet browsing (HTTP/HTTPS/QUIC), Ubuntu/Chrome/Antigravity
# APT updates, and Antigravity Remote Control (HTTPS + WebRTC STUN/TURN relays).
resource "google_compute_firewall" "allow_egress_web_and_remote_control" {
  name               = "${var.instance_name}-allow-egress-web"
  network            = google_compute_network.sandbox.id
  direction          = "EGRESS"
  priority           = 200
  target_tags        = [var.instance_name]
  destination_ranges = ["0.0.0.0/0"]

  allow {
    protocol = "tcp"
    ports    = concat(["80", "443"], var.extra_egress_tcp_ports)
  }

  allow {
    protocol = "udp"
    ports    = ["443", "3478", "19302-19309"]
  }
}

# Block all other outbound ports/protocols (direct external DNS port 53, SMTP,
# outbound SSH, arbitrary C2 ports). Host DNS uses GCP's on-host link-local
# resolver (169.254.169.254:53) via local root-owned dnsmasq.
resource "google_compute_firewall" "deny_all_other_egress" {
  name               = "${var.instance_name}-deny-egress-other"
  network            = google_compute_network.sandbox.id
  direction          = "EGRESS"
  priority           = 1000
  target_tags        = [var.instance_name]
  destination_ranges = ["0.0.0.0/0"]

  deny {
    protocol = "all"
  }
}

resource "google_compute_instance" "sandbox" {
  name                      = var.instance_name
  machine_type              = var.machine_type
  zone                      = var.gcp_zone
  tags                      = [var.instance_name]
  allow_stopping_for_update = true

  # Intentionally omit `service_account` so zero GCP IAM credentials or OAuth
  # tokens are attached to this VM's metadata server.

  boot_disk {
    initialize_params {
      image = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
      size  = var.boot_disk_size_gb
      type  = "pd-balanced"
    }
  }

  attached_disk {
    source      = google_compute_disk.data.id
    device_name = "sandbox-data"
    mode        = "READ_WRITE"
  }

  network_interface {
    network    = google_compute_network.sandbox.id
    subnetwork = google_compute_subnetwork.sandbox.id
    # Ephemeral public IP provides free outbound internet access (browser egress,
    # apt/GitHub, and outbound Antigravity Remote Control) while inbound traffic
    # remains completely blocked except via GCP IAP above.
    access_config {}
  }

  metadata = {
    enable-oslogin         = var.enable_oslogin ? "TRUE" : "FALSE"
    enable-oslogin-2fa     = var.enable_oslogin_2fa ? "TRUE" : "FALSE"
    block-project-ssh-keys = "TRUE"
    serial-port-enable     = "FALSE"
    user-data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
      repo_url                         = var.repo_url
      repo_ref                         = var.repo_ref
      sandbox_user                     = var.sandbox_user
      screen_resolution                = var.screen_resolution
      chrome_password_store            = var.chrome_password_store
      enable_chrome_service            = var.enable_chrome_service
      antigravity_permission_preset    = var.antigravity_permission_preset
      browser_js_execution_policy      = var.browser_js_execution_policy
      antigravity_disable_plugins      = var.antigravity_disable_plugins
      antigravity_disable_marketplace  = var.antigravity_disable_marketplace
      browser_allowed_domains          = var.browser_allowed_domains
      browser_denied_domains           = var.browser_denied_domains
      dns_blocked_domains              = var.dns_blocked_domains
      browser_download_allowed_domains = var.browser_download_allowed_domains
      browser_deny_downloads           = var.browser_deny_downloads
      browser_strict_allowlist         = var.browser_strict_allowlist
      enable_token_vault               = var.enable_token_vault
      token_vault_port                 = var.token_vault_port
      token_vault_extra_allowed_hosts  = var.token_vault_extra_allowed_hosts
      extra_egress_tcp_ports           = join(",", var.extra_egress_tcp_ports)
      data_device                      = "/dev/disk/by-id/google-sandbox-data"
    })
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }
}

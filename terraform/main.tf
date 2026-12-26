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

# Dedicated persistent data disk mounted at /data so browser profiles and
# Antigravity state survive boot-disk rebuilds or OS upgrades.
resource "google_compute_disk" "data" {
  name = "${var.instance_name}-data"
  type = "pd-balanced"
  zone = var.gcp_zone
  size = var.data_disk_size_gb

  lifecycle {
    prevent_destroy = false
  }
}

# Allow SSH strictly from Google Cloud's Identity-Aware Proxy (IAP) TCP
# forwarding range (35.235.240.0/20). All admin access (SSH and local port
# forwarding to noVNC) flows through `gcloud compute ssh --tunnel-through-iap`
# with zero VPN or network-stack changes on client devices.
resource "google_compute_firewall" "allow_iap_ssh" {
  name          = "${var.instance_name}-allow-iap-ssh"
  network       = var.network
  direction     = "INGRESS"
  priority      = 90
  target_tags   = [var.instance_name]
  source_ranges = ["35.235.240.0/20"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Explicitly block all other public inbound traffic to this VM.
resource "google_compute_firewall" "deny_all_ingress" {
  name          = "${var.instance_name}-deny-ingress"
  network       = var.network
  direction     = "INGRESS"
  priority      = 100
  target_tags   = [var.instance_name]
  source_ranges = ["0.0.0.0/0"]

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
    network = var.network
    # Ephemeral public IP provides free outbound internet access (browser egress,
    # apt/GitHub, and outbound Antigravity Remote Control) while inbound traffic
    # remains completely blocked except via GCP IAP above.
    access_config {}
  }

  metadata = {
    enable-oslogin = "FALSE"
    user-data = templatefile("${path.module}/cloud-init.yaml.tftpl", {
      repo_url                         = var.repo_url
      sandbox_user                     = var.sandbox_user
      screen_resolution                = var.screen_resolution
      chrome_password_store            = var.chrome_password_store
      browser_allowed_domains          = var.browser_allowed_domains
      browser_denied_domains           = var.browser_denied_domains
      browser_download_allowed_domains = var.browser_download_allowed_domains
      browser_deny_downloads           = var.browser_deny_downloads
      browser_strict_allowlist         = var.browser_strict_allowlist
      data_device                      = "/dev/disk/by-id/google-sandbox-data"
    })
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }
}

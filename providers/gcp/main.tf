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

# Explicitly block all public inbound traffic to this VM.
# All SSH and HTTPS desktop access goes privately over Tailscale.
resource "google_compute_firewall" "deny_all_ingress" {
  name        = "${var.instance_name}-deny-ingress"
  network     = var.network
  direction   = "INGRESS"
  priority    = 100
  target_tags = [var.instance_name]

  deny {
    protocol = "all"
  }

  source_ranges = ["0.0.0.0/0"]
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
    # Ephemeral public IP for outbound internet & direct Tailscale WireGuard NAT traversal
    access_config {}
  }

  metadata = {
    enable-oslogin = "FALSE"
    user-data = templatefile("${path.module}/../shared/cloud-init.yaml.tftpl", {
      repo_url              = var.repo_url
      sandbox_user          = var.sandbox_user
      ts_authkey            = var.ts_authkey
      ts_hostname           = var.ts_hostname
      ts_exit_node          = var.ts_exit_node
      screen_resolution     = var.screen_resolution
      chrome_password_store = var.chrome_password_store
      data_device           = "/dev/disk/by-id/google-sandbox-data"
    })
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }
}

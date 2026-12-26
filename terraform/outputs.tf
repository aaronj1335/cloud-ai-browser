output "instance_name" {
  description = "GCE instance name"
  value       = google_compute_instance.sandbox.name
}

output "zone" {
  description = "GCE zone"
  value       = google_compute_instance.sandbox.zone
}

output "ssh_command" {
  description = "Connect to the VM over GCP IAP SSH (no public ports or client VPN)"
  value       = "gcloud compute ssh ${var.sandbox_user}@${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id} --tunnel-through-iap"
}

output "desktop_tunnel_command" {
  description = "Forward the VM noVNC desktop to http://127.0.0.1:6080 over GCP IAP"
  value       = "gcloud compute ssh ${var.sandbox_user}@${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id} --tunnel-through-iap -- -N -L 127.0.0.1:6080:127.0.0.1:6080"
}

output "stop_command" {
  description = "Stop the VM when idle to pay only for persistent disk (~$4-5/mo)"
  value       = "gcloud compute instances stop ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id}"
}

output "start_command" {
  description = "Resume the stopped VM"
  value       = "gcloud compute instances start ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id}"
}

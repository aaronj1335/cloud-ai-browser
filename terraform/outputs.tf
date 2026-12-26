output "instance_name" {
  description = "GCE instance name"
  value       = google_compute_instance.sandbox.name
}

output "zone" {
  description = "GCE zone"
  value       = google_compute_instance.sandbox.zone
}

output "vpc_network" {
  description = "Dedicated isolated VPC network name"
  value       = google_compute_network.sandbox.name
}

output "data_disk_name" {
  description = "Persistent /data disk name"
  value       = google_compute_disk.data.name
}

output "ssh_command" {
  description = "Connect as your OS Login admin user over GCP IAP SSH (zero public ports or client VPN)"
  value       = "gcloud compute ssh ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id} --tunnel-through-iap -- -o ForwardAgent=no -o ForwardX11=no -o IdentitiesOnly=yes"
}

output "desktop_command" {
  description = "Open an on-demand authenticated native VNC session over GCP IAP"
  value       = "just open"
}

output "stop_command" {
  description = "Stop the VM when idle to pay only for persistent disk + snapshots"
  value       = "gcloud compute instances stop ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id}"
}

output "start_command" {
  description = "Resume the stopped VM"
  value       = "gcloud compute instances start ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id}"
}

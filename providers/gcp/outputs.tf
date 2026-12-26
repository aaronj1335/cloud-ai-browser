output "instance_name" {
  description = "GCE instance name"
  value       = google_compute_instance.sandbox.name
}

output "zone" {
  description = "GCE zone"
  value       = google_compute_instance.sandbox.zone
}

output "tailscale_ssh" {
  description = "Command to connect over Tailscale SSH once cloud-init completes (~2-3 min)"
  value       = "ssh ${var.sandbox_user}@${var.ts_hostname}"
}

output "stop_command" {
  description = "Stop the VM when idle to pay only for persistent disk (~$2-4/mo)"
  value       = "gcloud compute instances stop ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id}"
}

output "start_command" {
  description = "Resume the stopped VM"
  value       = "gcloud compute instances start ${google_compute_instance.sandbox.name} --zone=${google_compute_instance.sandbox.zone} --project=${var.gcp_project_id}"
}

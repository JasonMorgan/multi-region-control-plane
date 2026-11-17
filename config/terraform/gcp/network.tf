# A new custom-mode VPC beside the project's pre-existing `default`
# network, which this root leaves untouched.
resource "google_compute_network" "this" {
  name                    = "platform"
  auto_create_subnetworks = false

  depends_on = [google_project_service.this]
}

resource "google_compute_subnetwork" "regional" {
  for_each = var.regions

  name                     = "platform-${each.key}"
  network                  = google_compute_network.this.id
  region                   = each.value.region
  ip_cidr_range            = each.value.subnet_cidr
  private_ip_google_access = true
}

# Private Services Access: one VPC-wide peering range, used by every
# region's Cloud SQL instance attached to this network (database.tf) —
# Cloud SQL private IP doesn't peer per-region, it peers per-VPC.
resource "google_compute_global_address" "private_services" {
  name          = "platform-private-services"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 20
  network       = google_compute_network.this.id
}

resource "google_service_networking_connection" "private_services" {
  network                 = google_compute_network.this.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_services.name]

  depends_on = [google_project_service.this]
}

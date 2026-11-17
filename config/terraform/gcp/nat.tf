# No external IPs on any node (see compute.tf) — Cloud NAT is the only
# egress path (package installs, pulling images/charts, the Flux
# GitRepository's HTTPS fetch, etc.). One router+NAT per region, matching
# the per-region subnet.
resource "google_compute_router" "regional" {
  for_each = var.regions

  name    = "platform-${each.key}-router"
  network = google_compute_network.this.id
  region  = each.value.region
}

resource "google_compute_router_nat" "regional" {
  for_each = var.regions

  name                               = "platform-${each.key}-nat"
  router                             = google_compute_router.regional[each.key].name
  region                             = each.value.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"
}

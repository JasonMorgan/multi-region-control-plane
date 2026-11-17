# Global traffic: one global external proxy Network Load Balancer in TCP
# mode, so TLS passes through to the Platform untouched and clients see the
# cert-manager certificate (an HTTP(S) LB would need its own certificate).
#
# A TCP proxy can't route by hostname, so there are three frontends: the
# shared hostname with both regions as backends, and one per regional
# hostname with only that region's backends.
#
# Backends are compute.tf's per-zone unmanaged instance groups (named_port
# "https" -> 443), targeting the loft-endpoint NodePort Service
# (platform/platform-endpoint) on nodePort 443.

locals {
  # Backends grouped by region, for the two regional-only backend services.
  nodes_by_region = {
    for region_key in keys(var.regions) : region_key => [
      for k, ig in google_compute_instance_group.node : ig.self_link
      if local.nodes[k].region_key == region_key
    ]
  }
}

# Checks kube-proxy's own per-node health endpoint (healthCheckNodePort,
# platform/platform-endpoint/overlays/gcp), not the Platform directly:
# with the Service's externalTrafficPolicy: Local, this is what actually
# reports whether *this* node has a local, Ready Platform pod. It's plain
# HTTP (kube-proxy's health server doesn't speak TLS), unlike the Service's
# own port. firewall.tf's platform-allow-health-check rule admits Google's
# health-check ranges on this port too.
resource "google_compute_health_check" "platform" {
  name = "platform-endpoint-health"

  http_health_check {
    port         = 30444
    request_path = "/healthz"
  }

  # Generous relative to the 5s/5s/2 default, so a control-plane node under
  # load (leader election, DERP reconnect) doesn't flap out of the backend.
  check_interval_sec  = 10
  timeout_sec         = 5
  healthy_threshold   = 2
  unhealthy_threshold = 3
}

# One global backend service per frontend (shared + 2 regional).
#
# balancing_mode = CONNECTION: UTILIZATION/RATE need a managed instance
# group's autoscaler signal, and these are unmanaged groups.
# max_connections_per_instance is a soft scheduling cap, not a limit this
# cluster is expected to hit.
#
# timeout_sec is 1h so exec/logs/watch streams outlive the LB's idle
# timeout.
resource "google_compute_backend_service" "shared" {
  name                  = "platform-endpoint-shared"
  protocol              = "TCP"
  port_name             = "https"
  load_balancing_scheme = "EXTERNAL"
  timeout_sec           = 3600
  health_checks         = [google_compute_health_check.platform.id]

  dynamic "backend" {
    for_each = google_compute_instance_group.node
    content {
      group                        = backend.value.self_link
      balancing_mode               = "CONNECTION"
      max_connections_per_instance = 1000
    }
  }
}

resource "google_compute_backend_service" "regional" {
  for_each = var.regions

  name                  = "platform-endpoint-${each.key}"
  protocol              = "TCP"
  port_name             = "https"
  load_balancing_scheme = "EXTERNAL"
  timeout_sec           = 3600
  health_checks         = [google_compute_health_check.platform.id]

  dynamic "backend" {
    for_each = local.nodes_by_region[each.key]
    content {
      group                        = backend.value
      balancing_mode               = "CONNECTION"
      max_connections_per_instance = 1000
    }
  }
}

# A forwarding rule binds to one target proxy, and a target proxy to one
# backend service, hence 3 of everything rather than 1 LB with 3 listeners.
resource "google_compute_target_tcp_proxy" "shared" {
  name            = "platform-endpoint-shared"
  backend_service = google_compute_backend_service.shared.id
}

resource "google_compute_target_tcp_proxy" "regional" {
  for_each = var.regions

  name            = "platform-endpoint-${each.key}"
  backend_service = google_compute_backend_service.regional[each.key].id
}

# One global IP + forwarding rule per frontend.
resource "google_compute_global_address" "shared" {
  name = "platform-endpoint-shared"
}

resource "google_compute_global_address" "regional" {
  for_each = var.regions

  name = "platform-endpoint-${each.key}"
}

resource "google_compute_global_forwarding_rule" "shared" {
  name                  = "platform-endpoint-shared"
  ip_address            = google_compute_global_address.shared.address
  port_range            = "443"
  target                = google_compute_target_tcp_proxy.shared.id
  load_balancing_scheme = "EXTERNAL"
}

resource "google_compute_global_forwarding_rule" "regional" {
  for_each = var.regions

  name                  = "platform-endpoint-${each.key}"
  ip_address            = google_compute_global_address.regional[each.key].address
  port_range            = "443"
  target                = google_compute_target_tcp_proxy.regional[each.key].id
  load_balancing_scheme = "EXTERNAL"
}

# DNS: the shared hostname (config.loftHost) and each region's hostname
# (multiRegion.host) are siblings under the zone apex, all covered by
# platform/cert-manager-issuer's one wildcard Certificate (its domain comes
# from cert_manager_wildcard_domain, not loft_host).
resource "google_dns_record_set" "shared" {
  name         = "platform.${google_dns_managed_zone.this.dns_name}"
  managed_zone = google_dns_managed_zone.this.name
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_global_address.shared.address]
}

resource "google_dns_record_set" "regional" {
  for_each = var.regions

  name         = "${each.key}.${google_dns_managed_zone.this.dns_name}"
  managed_zone = google_dns_managed_zone.this.name
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_global_address.regional[each.key].address]
}

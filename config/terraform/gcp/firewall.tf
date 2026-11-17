locals {
  node_tag = "platform-node"
}

# Fixed, Google-documented range for IAP TCP forwarding — not tenant- or
# region-specific. SSH only; there's no console/VNC path to these VMs by design.
resource "google_compute_firewall" "iap_ssh" {
  name        = "platform-allow-iap-ssh"
  network     = google_compute_network.this.id
  direction   = "INGRESS"
  target_tags = [local.node_tag]

  source_ranges = ["35.235.240.0/20"]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }
}

# Google's fixed L4/L7 load-balancer source ranges — these carry both the
# health check AND, for a proxy-based LB like loadbalancer.tf's TCP proxy,
# the actual proxied client traffic itself, so this rule is the one
# admitting real requests, not just probes. 30443 is the loft-endpoint
# NodePort, 30444 its healthCheckNodePort (platform/platform-endpoint/
# overlays/gcp). The API server's --service-node-port-range comes from
# node_port_range in every env's group_vars (30000-32767 for GCP; neither
# port here needs it widened below that).
resource "google_compute_firewall" "health_check" {
  name        = "platform-allow-health-check"
  network     = google_compute_network.this.id
  direction   = "INGRESS"
  target_tags = [local.node_tag]

  source_ranges = [
    "130.211.0.0/22",
    "35.191.0.0/16",
  ]

  allow {
    protocol = "tcp"
    ports    = ["30443", "30444"]
  }
}

# Cluster-internal traffic (Kubernetes API, etcd peers, Cilium, daemon_lb),
# scoped per region: each region is its own independent 3-node cluster (see
# docs/architecture.md — "a separate 3-node cluster sharing the one Cloud
# SQL database, not nodes joining us-east4's cluster") that never talks to
# the other region at the node level, so source_ranges is that region's own
# subnet only. target_service_accounts (iam.tf's per-region identity),
# not local.node_tag, is what actually enforces the split — tags are
# shared across both regions' nodes and firewall rules can't match on the
# *destination's* subnet, only on the matching interface's tag/SA.
# Still all tcp/udp/icmp within that scope, matching the local-VM harness's
# `allow-internal` rule; narrow the protocol/port list once the exact set
# vCluster Standalone + embedded etcd + Cilium need is pinned down and
# verified (see the platform-endpoint plan's phase 2b) — getting that
# wrong is an availability risk for control-plane/etcd traffic, not a
# style issue, so it isn't guessed at here.
resource "google_compute_firewall" "internal" {
  for_each = var.regions

  name      = "platform-allow-internal-${each.key}"
  network   = google_compute_network.this.id
  direction = "INGRESS"

  source_ranges           = [each.value.subnet_cidr]
  target_service_accounts = [google_service_account.regional[each.key].email]

  allow {
    protocol = "tcp"
  }
  allow {
    protocol = "udp"
  }
  allow {
    protocol = "icmp"
  }
}

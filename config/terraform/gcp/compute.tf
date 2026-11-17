data "google_compute_image" "ubuntu_2404" {
  family  = "ubuntu-2404-lts-amd64"
  project = "ubuntu-os-cloud"
}

locals {
  # One entry per node: "<region>-<index>" -> {region_key, index, zone}.
  nodes = {
    for pair in setproduct(keys(var.regions), range(var.nodes_per_region)) :
    "${pair[0]}-${pair[1]}" => {
      region_key = pair[0]
      index      = pair[1]
      zone       = "${var.regions[pair[0]].region}-${var.zones_per_region[pair[1]]}"
    }
  }
}

resource "google_compute_instance" "node" {
  for_each = local.nodes

  name         = "platform-${each.key}"
  machine_type = var.machine_type
  zone         = each.value.zone
  tags         = [local.node_tag]

  # scripts/gcp-stop.sh / gcp-start.sh toggle var.environment_active to stop
  # every node overnight without destroying anything — see that variable's
  # own comment. Internal IPs are stable across stop/start (only deletion
  # releases them), so inventory.ini never needs regenerating for this.
  desired_status = var.environment_active ? "RUNNING" : "TERMINATED"

  boot_disk {
    initialize_params {
      image = data.google_compute_image.ubuntu_2404.self_link
      size  = var.boot_disk_size_gb
      type  = "pd-ssd"
    }
  }

  # No access_config block: no external IP on any node; reach the cluster
  # through an IAP tunnel. GCE names this image family's NIC "ens4" (AWS
  # uses "ens5"); group_vars' primary_interface must match.
  network_interface {
    subnetwork = google_compute_subnetwork.regional[each.value.region_key].id
  }

  service_account {
    email  = google_service_account.regional[each.value.region_key].email
    scopes = ["cloud-platform"]
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  metadata = {
    enable-oslogin = "TRUE"
  }

  # The ubuntu-2404-lts-amd64 family moves with each Canonical release, and an
  # image change forces replacement, so a gcp-start.sh resume could destroy
  # every node. Ignore the image after creation; taint an instance
  # deliberately for a real OS upgrade.
  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}

# Unmanaged instance groups are zonal, so this is one group per node/zone,
# not per region. loadbalancer.tf's backend services take each region's
# per-zone groups as separate backends.
resource "google_compute_instance_group" "node" {
  for_each = local.nodes

  name      = "platform-${each.key}"
  zone      = each.value.zone
  network   = google_compute_network.this.id
  instances = [google_compute_instance.node[each.key].self_link]

  # 30443, not 443: the Service's nodePort (platform/platform-endpoint/
  # overlays/gcp) — decoupled from the public port 443 clients/DNS see,
  # which loadbalancer.tf's forwarding rules still terminate.
  named_port {
    name = "https"
    port = 30443
  }
}

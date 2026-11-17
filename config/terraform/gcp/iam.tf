# One least-privilege service account per region for the VMs (not
# roles/editor, not shared across regions). Workload Identity Federation
# for per-pod identity is a possible later step.
resource "google_service_account" "regional" {
  for_each = var.regions

  account_id   = "platform-${each.key}"
  display_name = "vCluster Platform nodes — ${each.key}"

  depends_on = [google_project_service.this]
}

resource "google_project_iam_member" "regional_logging" {
  for_each = var.regions

  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = "serviceAccount:${google_service_account.regional[each.key].email}"
}

resource "google_project_iam_member" "regional_monitoring" {
  for_each = var.regions

  project = var.project_id
  role    = "roles/monitoring.metricWriter"
  member  = "serviceAccount:${google_service_account.regional[each.key].email}"
}

# Needed for the Cloud SQL Auth Proxy sidecar.
resource "google_project_iam_member" "regional_cloudsql_client" {
  for_each = var.regions

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.regional[each.key].email}"
}

# cert-manager's DNS-01 solver runs as the node SA. Project-level, not
# zone-scoped: the solver calls ManagedZones.List to find the zone, which a
# binding on one zone can't grant (a zone-scoped binding 403s).
resource "google_project_iam_member" "regional_dns_admin" {
  for_each = var.regions

  project = var.project_id
  role    = "roles/dns.admin"
  member  = "serviceAccount:${google_service_account.regional[each.key].email}"
}

# Human access: IAP tunnel + OS Login, no SSH keys, no external IPs.
resource "google_project_iam_member" "iap_tunnel_users" {
  for_each = toset(var.iap_ssh_members)

  project = var.project_id
  role    = "roles/iap.tunnelResourceAccessor"
  member  = each.value
}

resource "google_project_iam_member" "os_login_users" {
  for_each = toset(var.iap_ssh_members)

  project = var.project_id
  role    = "roles/compute.osLogin"
  member  = each.value
}

# Shared identity for the embedded kine connection only, a deliberate
# exception to per-region identities. Root cause it fixes: with per-region
# identities, each region wrote a different dataSource into the shared
# loft-manager-config Secret, and each write tripped the other region's
# "Config change detected, will restart Loft" watcher, so both regions
# restarted in a loop. With one identity the value is identical everywhere.
#
# Reached via impersonation (google_service_account_iam_member below):
# --impersonate-service-account makes the Cloud SQL proxy act as this SA,
# including for --auto-iam-authn's DB login, so no long-lived key exists.
resource "google_service_account" "kine_shared" {
  account_id   = "platform-kine-shared"
  display_name = "vCluster Platform embedded-kine connection (shared across regions)"

  depends_on = [google_project_service.this]
}

# Per cloud-sql-proxy's own docs: the IMPERSONATED identity is the one that
# actually calls the Cloud SQL Admin API and logs into Postgres, so these
# three go on kine_shared, not on the calling/ambient regional SAs (which
# only need serviceAccountTokenCreator on kine_shared, granted below).
resource "google_project_iam_member" "kine_shared_cloudsql_client" {
  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.kine_shared.email}"
}

resource "google_project_iam_member" "kine_shared_service_usage_consumer" {
  project = var.project_id
  role    = "roles/serviceusage.serviceUsageConsumer"
  member  = "serviceAccount:${google_service_account.kine_shared.email}"
}

resource "google_project_iam_member" "kine_shared_cloudsql_instance_user" {
  project = var.project_id
  role    = "roles/cloudsql.instanceUser"
  member  = "serviceAccount:${google_service_account.kine_shared.email}"
}

# Lets each region's own node SA mint a short-lived token to act as
# kine_shared — a resource-level binding on kine_shared itself (not a
# project-level role), so what each region's node SA gains is narrowly
# "can impersonate this one SA," not "can impersonate anything."
resource "google_service_account_iam_member" "kine_shared_impersonation" {
  for_each = var.regions

  service_account_id = google_service_account.kine_shared.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.regional[each.key].email}"
}

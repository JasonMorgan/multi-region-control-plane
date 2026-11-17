output "project_id" {
  description = "GCP project ID — scripts/gcp-tofu-to-inventory.sh writes it into each region's inventory.ini."
  value       = var.project_id
}

output "node_internal_ips" {
  description = "Internal IP per node, keyed by <region>-<index> — scripts/gcp-tofu-to-inventory.sh writes these into each region's inventory.ini."
  value       = { for k, inst in google_compute_instance.node : k => inst.network_interface[0].network_ip }
}

output "node_zones" {
  description = "Zone per node, keyed the same way as node_internal_ips."
  value       = { for k, v in local.nodes : k => v.zone }
}

output "node_names" {
  description = "GCE instance name per node, keyed the same way as node_internal_ips."
  value       = { for k, inst in google_compute_instance.node : k => inst.name }
}

output "node_instance_groups" {
  description = "Self-link per per-zone unmanaged instance group, read by loadbalancer.tf's regional backend services."
  value       = { for k, ig in google_compute_instance_group.node : k => ig.self_link }
}

output "regional_service_accounts" {
  description = "Service account email per region (the node identity)."
  value       = { for k, sa in google_service_account.regional : k => sa.email }
}

output "kine_shared_service_account" {
  description = "Shared Cloud SQL IAM identity for the embedded kine connection only (iam.tf/database.tf's kine_shared). The db-grants Job grants this user schema access, and both regions' group_vars impersonate it via sidecar_containers_block's --impersonate-service-account."
  value       = google_service_account.kine_shared.email
}

output "db_primary_private_ip" {
  description = "Cloud SQL primary's private IP (database.tf assigns this to the region-a slot) — no public IP exists."
  value       = google_sql_database_instance.primary.private_ip_address
}

output "db_replica_private_ip" {
  description = "Cloud SQL DR replica's private IP (database.tf assigns this to the region-b slot)."
  value       = google_sql_database_instance.replica.private_ip_address
}

output "db_connection_name" {
  description = "Cloud SQL primary's connection name. Use db_write_endpoint for the proxy sidecar instead."
  value       = google_sql_database_instance.primary.connection_name
}

# A switchover swaps which instance holds the primary role without renaming
# either one, so a proxy dialing db_connection_name keeps hitting the
# demoted, read-only instance. psa_write_endpoint is a DNS name Cloud SQL
# repoints to the current primary. It is populated only after the DR replica
# is designated (database.tf's terraform_data.dr_replica_designation, same
# apply). cluster/flux-bootstrap writes it into each GCP region's
# cluster-config ConfigMap.
output "db_write_endpoint" {
  description = "Cloud SQL's PSA write-endpoint DNS name — always resolves to whichever instance currently holds the primary role, even after a switchover or replica failover. Point the cloud-sql-proxy sidecar at this instead of db_connection_name/a fixed instance name. Set by the DR-replica designation in database.tf (same apply)."
  value       = try(data.google_sql_database_instance.primary.replication_cluster[0].psa_write_endpoint, "")
}

output "dns_zone_name_servers" {
  description = "Name servers for the platform zone — delegate these at the domain's registrar (manual, one-time, outside this repo)."
  value       = google_dns_managed_zone.this.name_servers
}

output "loft_endpoint_ips" {
  description = "Global IPs for the shared hostname and each regional hostname, keyed to match the DNS records loadbalancer.tf creates (\"shared\", then each region name)."
  value = merge(
    { shared = google_compute_global_address.shared.address },
    { for k, addr in google_compute_global_address.regional : k => addr.address }
  )
}

# The built-in postgres user's password (database.tf). Read by
# platform/secrets (group_vars db_superuser.password_tofu_output) and seeded
# into OpenBao for the db-grants Job; never printed.
output "db_postgres_password" {
  value     = random_password.db_postgres.result
  sensitive = true
}

output "acme_email" {
  description = "Let's Encrypt account email, read by cluster/flux-bootstrap into cluster-config (cluster_config_tofu_outputs)."
  value       = var.acme_email
}

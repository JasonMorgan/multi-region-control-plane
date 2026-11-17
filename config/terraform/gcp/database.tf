# Cloud SQL for PostgreSQL, Enterprise Plus edition (HA, point-in-time
# recovery, cross-region DR replica, private IP). Chosen over AlloyDB
# because its auto-reinstating failover is still Preview and this is a small
# transactional Kine workload. google-beta is needed for `edition` and the
# cross-region replica.
#
# The Platform authenticates with IAM through the Cloud SQL Auth Proxy
# sidecar, with no password. The one stored password is the built-in
# postgres user's, for the db-grants Job only (root_password below).
resource "random_password" "db_postgres" {
  length  = 32
  special = false
}

resource "google_sql_database_instance" "primary" {
  provider = google-beta

  name             = "platform-db-primary"
  project          = var.project_id
  # region-a is an arbitrary choice of slot for the Cloud SQL primary —
  # independent of the env/directory naming (config/ansible/global/envs/
  # gcp_region_a) and of which instance Cloud SQL itself treats as primary
  # after a real switchover (outputs.tf's db_write_endpoint tracks that).
  region           = var.regions["region-a"].region
  database_version = "POSTGRES_16"

  settings {
    tier              = var.db_tier
    edition           = "ENTERPRISE_PLUS"
    availability_type = "REGIONAL"
    disk_size         = var.db_disk_size_gb
    # Toggled by scripts/gcp-stop.sh / gcp-start.sh via var.environment_active.
    activation_policy = var.environment_active ? "ALWAYS" : "NEVER"

    backup_configuration {
      enabled                        = true
      point_in_time_recovery_enabled = true
    }

    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.this.id
    }

    database_flags {
      name  = "cloudsql.iam_authentication"
      value = "on"
    }
  }

  # The built-in postgres user's password, stored so the db-grants Job
  # (platform/db-grants/) can run the GRANTs before the Platform's first
  # start. platform/secrets reads it with `tofu output -raw
  # db_postgres_password` and seeds it into each region's OpenBao. It lives
  # in the (local, gitignored) state file.
  root_password = random_password.db_postgres.result

  # Off because this is a demo repo. Set true in production: the database
  # holds all Platform state.
  deletion_protection = false

  depends_on = [google_service_networking_connection.private_services]
}

# Cross-region DR replica (asynchronous: an unplanned failover can lose
# recent writes; a planned switchover loses none).
#
# The DR-replica designation (`replication_cluster.failover_dr_replica_name`
# on the primary) is required before switchover/promote-replica --failover
# accept this replica, and before Cloud SQL populates the PSA write
# endpoint. It can't be set inline on the primary: the API only accepts it
# once both instances exist, and a primary -> replica dependency would be a
# graph cycle. terraform_data.dr_replica_designation below sets it in the
# same apply.
resource "google_sql_database_instance" "replica" {
  provider = google-beta

  name                 = "platform-db-replica"
  project              = var.project_id
  # region-b, the other slot — see the matching comment on the primary above.
  region               = var.regions["region-b"].region
  database_version     = "POSTGRES_16"
  master_instance_name = google_sql_database_instance.primary.name

  settings {
    tier    = var.db_tier
    edition = "ENTERPRISE_PLUS"
    # No activation_policy toggle: Cloud SQL rejects NEVER on a replica, so
    # the replica keeps running (and costing) while gcp-stop.sh stops the
    # primary and the nodes.

    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.this.id
    }

    # IAM database auth is not enabled on a read replica automatically, even
    # when the primary has it. Without this flag, IAM-authenticated proxy
    # connections failed for 8+ minutes after a switchover, until Cloud SQL
    # reconciled the promoted replica on its own.
    database_flags {
      name  = "cloudsql.iam_authentication"
      value = "on"
    }
  }

  # Off because this is a demo repo. Set true in production.
  deletion_protection = false

  depends_on = [google_service_networking_connection.private_services]
}

resource "google_sql_database" "loft" {
  name     = "loft"
  instance = google_sql_database_instance.primary.name
}

# The DB user for the embedded kine connection's shared identity (iam.tf's
# google_service_account.kine_shared). Both regions impersonate this one SA,
# so config.database.dataSource is identical in both regions; see iam.tf.
# The DB username is the SA email minus ".gserviceaccount.com" (Cloud SQL's
# IAM-auth convention).
resource "google_sql_user" "kine_shared" {
  name     = trimsuffix(google_service_account.kine_shared.email, ".gserviceaccount.com")
  instance = google_sql_database_instance.primary.name
  type     = "CLOUD_IAM_SERVICE_ACCOUNT"
}

# Sets the DR-replica designation described above, once both instances
# exist. A metadata-only patch on the primary (no downtime, no data
# movement) and idempotent, so a rerun is harmless. It then waits for Cloud
# SQL to populate the PSA write endpoint, which can lag the patch by a few
# seconds. Runs with the operator's own `gcloud` credentials (same identity
# as the rest of this apply).
#
# Re-runs only if either instance is replaced. After a real switchover the
# roles swap but the designation is maintained by Cloud SQL itself, so no
# rerun is needed (or wanted) then.
resource "terraform_data" "dr_replica_designation" {
  triggers_replace = [
    google_sql_database_instance.primary.id,
    google_sql_database_instance.replica.id,
  ]

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      gcloud sql instances patch ${google_sql_database_instance.primary.name} \
        --project=${var.project_id} \
        --failover-dr-replica-name=${google_sql_database_instance.replica.name} --quiet
      for _ in $(seq 1 60); do
        ep="$(gcloud sql instances describe ${google_sql_database_instance.primary.name} \
          --project=${var.project_id} --format='value(replicationCluster.psaWriteEndpoint)')"
        if [ -n "$ep" ]; then echo "write endpoint: $ep"; exit 0; fi
        sleep 5
      done
      echo "DR designation set, but the PSA write endpoint never appeared" >&2
      exit 1
    EOT
  }
}

# Re-reads the primary after the designation above, so the db_write_endpoint
# output is populated in the same apply rather than on the next refresh.
data "google_sql_database_instance" "primary" {
  provider = google-beta

  name    = google_sql_database_instance.primary.name
  project = var.project_id

  depends_on = [terraform_data.dr_replica_designation]
}

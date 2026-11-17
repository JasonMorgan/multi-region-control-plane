terraform {
  required_version = ">= 1.7.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    # Only google-beta resources here: google_sql_database_instance's
    # `edition = "ENTERPRISE_PLUS"` and cross-region read replica are still
    # beta-provider-gated as of provider 6.x.
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 6.0"
    }
    # random_password for the built-in postgres user (database.tf).
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # No backend block: state is local (config/terraform/gcp/terraform.tfstate,
  # gitignored), the simplest setup for a single-operator build. To move to
  # shared remote state later (multi-operator or production), add back
  #   backend "gcs" { prefix = "gcp-multi-region" }
  # run scripts/gcp-backend-bootstrap.sh, fill in backend.hcl from
  # backend.hcl.example, and run `tofu init -backend-config=backend.hcl
  # -migrate-state`. See README.md's "State" section.
}

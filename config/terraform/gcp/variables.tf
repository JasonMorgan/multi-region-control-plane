variable "project_id" {
  description = "GCP project ID. The real value is CHANGEME in every tracked file — set it in terraform.tfvars (gitignored)."
  type        = string
}

variable "domain" {
  description = "Public domain for the multi-region Platform (apex/shared/regional hostnames). CHANGEME."
  type        = string
}

variable "acme_email" {
  description = "Let's Encrypt account email for cert-manager's ClusterIssuers. Not used by any resource: cluster/flux-bootstrap reads it back as a tofu output into each region's cluster-config. CHANGEME."
  type        = string
}

variable "iap_ssh_members" {
  description = "IAM members (e.g. \"user:you@example.com\") granted roles/iap.tunnelResourceAccessor + roles/compute.osLogin, for IAP-tunneled SSH — there are no external IPs on these VMs, so this is the only way in."
  type        = list(string)
}

variable "regions" {
  description = "One Global Standalone HA environment per region: 3 control-plane nodes each, in their own subnet. Keyed by a generic slot name (region-a/region-b), not the real region — scripts/gcp-tofu-to-inventory.sh and the config/ansible/global/envs/gcp_<slot, underscored> directories key off these slot names too, so a future deployment can point either slot at any real region without renaming anything. The actual GCP region each slot uses lives in that slot's own `region` field. Hyphenated, not underscored: this key is interpolated directly into GCE/IAM resource names (e.g. \"platform-$${key}\"), which GCP rejects if they contain an underscore."
  type = map(object({
    region      = string
    subnet_cidr = string
  }))
  default = {
    region-a = {
      region      = "us-east4"
      subnet_cidr = "10.80.0.0/20"
    }
    region-b = {
      region      = "us-central1"
      subnet_cidr = "10.81.0.0/20"
    }
  }
}

variable "nodes_per_region" {
  description = "Control-plane nodes per region (3 for Standalone HA quorum — see docs/architecture.md's \"High availability\" section). Changing this needs matching changes to the zone list below, not just the count."
  type        = number
  default     = 3
}

variable "zones_per_region" {
  description = "Zone suffixes used for the nodes_per_region nodes in every region, one node per zone for AZ spread. Both regions in the default `regions` map have a/b/c zones — revisit if nodes_per_region, zones_per_region, or the real regions in `regions` change."
  type        = list(string)
  default     = ["a", "b", "c"]
}

variable "machine_type" {
  description = "GCE machine type per node. Sized up from AWS Global's t3.large (2 vCPU/8GB) — each node here also runs a 3-replica multi-region Platform plus the Cloud SQL Auth Proxy sidecar, not a single-replica one."
  type        = string
  default     = "e2-standard-4"
}

variable "boot_disk_size_gb" {
  description = "Boot disk size per node — matches AWS Global's 60GB root volume."
  type        = number
  default     = 60
}

variable "db_tier" {
  description = "Cloud SQL machine tier. UNVERIFIED placeholder — Enterprise Plus edition uses its own tier family (e.g. db-perf-optimized-N-*); confirm with `gcloud sql tiers list --project=<real-project-id>` once sqladmin.googleapis.com is enabled (this root's own apis.tf enables it) and set the real value in terraform.tfvars before apply."
  type        = string
  default     = "db-perf-optimized-N-2"
}

variable "db_disk_size_gb" {
  description = "Cloud SQL primary/replica disk size."
  type        = number
  default     = 100
}

# One toggle for the whole environment's running-vs-stopped state, managed
# the same way as everything else in this root: a `tofu apply`, not a
# parallel gcloud script that could drift from what Terraform thinks is
# true. Stopping (not destroying) preserves every disk, the DNS zone (so
# the NS delegation at the domain's registrar — a manual, one-time,
# outside-this-repo step — never needs redoing), and all in-cluster state
# (etcd, the issued TLS cert, Flux's own reconciled state) exactly as left.
# See scripts/gcp-stop.sh / gcp-start.sh.
variable "environment_active" {
  description = "false stops every node (google_compute_instance.desired_status = TERMINATED) and both Cloud SQL instances (activation_policy = NEVER) in place, without destroying anything. true (the default) starts them back up. Toggled by scripts/gcp-stop.sh / gcp-start.sh, not meant to be hand-edited in terraform.tfvars."
  type        = bool
  default     = true
}

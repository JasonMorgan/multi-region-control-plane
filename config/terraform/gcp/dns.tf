# One public zone for the apex/shared/regional hostnames. Delegate its NS
# records at the domain's registrar once `tofu apply` prints
# dns_zone_name_servers (manual, one-time).
resource "google_dns_managed_zone" "this" {
  name        = "platform"
  dns_name    = "${var.domain}."
  description = "Public zone for the multi-region vCluster Platform"
}

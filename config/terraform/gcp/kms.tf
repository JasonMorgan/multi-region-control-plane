# Cloud KMS auto-unseal key for OpenBao (platform/openbao/). One key in the
# "global" location, shared by both regions: reachable from any region, so a
# regional KMS outage can't block unseal in just that region. Only the key
# is shared; each region's OpenBao calls Encrypt/Decrypt under its own node
# SA (google_service_account.regional, iam.tf).
resource "google_kms_key_ring" "openbao_unseal" {
  name     = "openbao-unseal"
  location = "global"

  depends_on = [google_project_service.this]
}

resource "google_kms_crypto_key" "openbao_unseal" {
  name     = "openbao-unseal-key"
  key_ring = google_kms_key_ring.openbao_unseal.id
  purpose  = "ENCRYPT_DECRYPT"

  # No rotation_period: OpenBao's gcpckms seal only needs to decrypt its one
  # stored barrier key blob on every unseal — an automatic rotation would
  # create new key versions Cloud KMS must keep around for that blob to stay
  # decryptable, for no real security benefit here (unlike data encryption
  # keys, this one never encrypts new data after OpenBao's first init).
  # Rotate manually if ever needed; Cloud KMS keeps prior versions able to
  # decrypt regardless.

  lifecycle {
    # A GCP KMS key ring/key can't actually be deleted via the API (only
    # individual key VERSIONS can be scheduled for destruction) — this just
    # guards against Terraform trying to recreate it (which would silently
    # orphan the old one and break every live OpenBao unseal) over a
    # careless config change.
    prevent_destroy = true
  }

  depends_on = [google_project_service.this]
}

# Lets each region's node SA use this one key (resource-level, not a
# project-wide KMS role).
resource "google_kms_crypto_key_iam_member" "openbao_unseal_regional" {
  for_each = var.regions

  crypto_key_id = google_kms_crypto_key.openbao_unseal.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${google_service_account.regional[each.key].email}"
}

# cryptoKeyEncrypterDecrypter lacks cloudkms.cryptoKeys.get, which
# OpenBao's gcpckms seal calls on every startup to check the key exists
# (without it openbao-0 crash-loops with "error checking key existence ...
# PermissionDenied"). roles/cloudkms.viewer is the predefined role that
# includes it.
resource "google_kms_crypto_key_iam_member" "openbao_unseal_regional_viewer" {
  for_each = var.regions

  crypto_key_id = google_kms_crypto_key.openbao_unseal.id
  role          = "roles/cloudkms.viewer"
  member        = "serviceAccount:${google_service_account.regional[each.key].email}"
}

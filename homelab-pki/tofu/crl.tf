resource "pki_crl" "ca" {
  ca_certificate_pem = pki_certificate_authority.ca.certificate_pem
  ca_private_key_pem = pki_certificate_authority.ca.private_key_pem

  next_update = "168h"
  # Without this the provider regenerates only after nextUpdate has passed,
  # and Envoy and python-envoy-authz reject every client certificate until
  # the next 6-hourly pki-crl-refresh run. 72h leaves three days for a broken
  # refresh to be noticed (pki-crl-alerts.yaml).
  early_regenerate = "72h"

  dynamic "revoked" {
    for_each = local.revoked_serials
    content {
      serial_number = revoked.value.serial_number
      reason        = lookup(revoked.value, "reason", null)
      revoked_at    = lookup(revoked.value, "revoked_at", null)
    }
  }
}

resource "kubernetes_secret_v1" "crl" {
  metadata {
    name      = "pki-crl"
    namespace = "homelab-pki"
  }

  binary_data = { "crl.pem" = pki_crl.ca.crl_base64 }
  type        = "Opaque"
}

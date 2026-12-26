# Adding or removing a device means editing this file and committing --
# the kustomize ConfigMap hash rolls the reconcile Job on the next Argo
# sync (see homelab-pki/README.md).

locals {
  users = {
    nick = {
      key  = { algorithm = "RSA", size = 2048 }
      ekus = ["clientAuth"]
      identity = {
        surname                    = "Venenga"
        given_name                 = "Nick"
        display_name               = "Nick V"
        organization               = "homelab"
        uid                        = "nick"
        primary_email              = "nick@venenga.com"
        additional_email_addresses = ["nijave@gmail.com"]
      }
      devices = ["nick-desktop", "nick-ipad", "nick-xps", "nick-pixel7", "nick-p11pro", "office-pc", "nick-mbp"]
    }
    # The sleep-analyzer worker's Home Assistant client certificate (plan 5c,
    # owner decision O4). One service, one device: the reconcile Job writes
    # Secret pki-sleep-worker in namespace homelab-pki, and External Secrets
    # copies it into namespace sleep-analyzer
    # (sleep-analyzer/ha-client-tls.sleep-analyzer.yaml). No surname, given
    # name or email: the certificate is a service's, not a person's.
    sleep-worker = {
      key  = { algorithm = "RSA", size = 2048 }
      ekus = ["clientAuth"]
      identity = {
        display_name = "sleep-analyzer worker"
        organization = "homelab"
        uid          = "sleep-worker"
      }
      devices = ["sleep-worker"]
    }
    # The blackbox-exporter's client certificate for Contour mandatory mTLS
    # (rss.nickv.me). One service, one device: the reconcile Job writes Secret
    # pki-blackbox-exporter in namespace homelab-pki, and External Secrets
    # copies it into namespace monitoring
    # (blackbox-exporter-mtls.yaml). No surname, given name or email: the
    # certificate is a service's, not a person's.
    blackbox-exporter = {
      key  = { algorithm = "RSA", size = 2048 }
      ekus = ["clientAuth"]
      identity = {
        display_name = "blackbox exporter"
        organization = "homelab"
        uid          = "blackbox-exporter"
      }
      devices = ["blackbox-exporter"]
    }
    kara = {
      key  = { algorithm = "RSA", size = 2048 }
      ekus = ["clientAuth"]
      identity = {
        surname       = "Gilmore"
        given_name    = "Kara"
        display_name  = "Kara G"
        organization  = "homelab"
        uid           = "kara"
        primary_email = "karakgilmore@gmail.com"
      }
      devices = ["kara-iphone", "kara-ipad"]
    }
  }

  # Flatten users -> devices to device name -> merged identity + key/ekus,
  # so for_each can key on a stable identifier (device name) instead of a
  # provider-computed value like serial number.
  devices = merge([
    for uname, u in local.users : {
      for d in u.devices : d => merge(u.identity, {
        user = uname
        key  = u.key
        ekus = u.ekus
      })
    }
  ]...)

  device_domain   = "ha.apps.somemissing.info"
  device_validity = "175320h" # 20 years

  # Ordered DN attribute list per device: fixed order (commonName, uid,
  # displayName, givenName, surname, organization, then any
  # organizationalUnits), skipping unset optional fields.
  device_attributes = {
    for name, d in local.devices : name => concat(
      [{ oid = "commonName", value = lookup(d, "common_name", "${name}.${local.device_domain}") }],
      lookup(d, "uid", null) != null ? [{ oid = "uid", value = d.uid }] : [],
      lookup(d, "display_name", null) != null ? [{ oid = "displayName", value = d.display_name }] : [],
      lookup(d, "given_name", null) != null ? [{ oid = "givenName", value = d.given_name }] : [],
      lookup(d, "surname", null) != null ? [{ oid = "surname", value = d.surname }] : [],
      lookup(d, "organization", null) != null ? [{ oid = "organization", value = d.organization }] : [],
      [for ou in lookup(d, "organizational_units", []) : { oid = "organizationalUnit", value = ou }]
    )
  }

  # Revoke a device: add { serial_number = "<serial>", reason = "..." } here
  # (look up the current serial via `tofu output device_serials`), then
  # commit/push. See homelab-pki/README.md.
  revoked_serials = [
    # Pre-homelab-pki (ca.sh) certs without a subject UID, superseded by
    # homelab-pki device certificates.
    {
      serial_number = "1003" # pixel7.ha.apps.somemissing.info (2025-02-26)
      reason        = "superseded"
    },
    {
      serial_number = "1004" # kara-iphone.ha.apps.somemissing.info (2025-02-26)
      reason        = "superseded"
    },
    {
      serial_number = "1005" # nick-xps.ha.apps.somemissing.info (2025-03-04)
      reason        = "superseded"
    },
    {
      serial_number = "1006" # nick-ipad.ha.apps.somemissing.info (2025-12-13)
      reason        = "superseded"
    },
    {
      serial_number = "1007" # nick-desktop.ha.apps.somemissing.info (2026-03-28)
      reason        = "superseded"
    },
  ]
}

locals {
  # Names with an A record pointing at mandark. Every public route is a CNAME to
  # external, relay is a CNAME to mandark, and CAA lookups follow CNAMEs - so these
  # two cover every hostname the edge answers for. The apex is left alone on purpose:
  # Cloudflare (proxied records, Universal SSL) and Migadu issue certificates under it.
  edge_caa_domain    = "ajgon.casa"
  edge_caa_hostnames = ["external", "mandark"]

  # cert-manager ClusterIssuer letsencrypt-production (status.acme.uri).
  letsencrypt_account_uri = "https://acme-v02.api.letsencrypt.org/acme/acct/3581677421"
}

# Whoever controls mandark answers HTTP-01 / TLS-ALPN-01 for these names and could get
# a certificate for them, defeating the TLS passthrough. Only our own ACME account,
# validating over DNS, may issue (RFC 8657).
resource "cloudflare_dns_record" "edge_caa" {
  for_each = toset(local.edge_caa_hostnames)

  zone_id = var.domains[local.edge_caa_domain].zone_id
  name    = "${each.key}.${local.edge_caa_domain}"
  type    = "CAA"
  ttl     = 1
  data = {
    flags = 0
    tag   = "issue"
    value = "letsencrypt.org; validationmethods=dns-01; accounturi=${local.letsencrypt_account_uri}"
  }
}

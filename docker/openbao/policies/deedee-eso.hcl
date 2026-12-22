# external-secrets ClusterSecretStore "openbao": every ExternalSecret extracts deedee/kubernetes/<ns>/<app>.
# Login: JWT auth role "eso" on auth/jwt-deedee with the external-secrets ServiceAccount (see ../README.md).
path "deedee/data/kubernetes/*" {
  capabilities = ["read"]
}

# Migadu account shared with ansible (PBS/PVE notifications), read by smtp-relay.
path "deedee/data/external/email" {
  capabilities = ["read"]
}

# UniFi gateway URL + RO/RW API keys, shared with the NAS (traefik-to-unifi).
path "deedee/data/external/unifi" {
  capabilities = ["read"]
}

# Cloudflare DNS token + ajgon.casa zone ID, read by cert-manager and external-dns-cloudflare.
path "deedee/data/external/cloudflare" {
  capabilities = ["read"]
}

# No-scope GitHub token for public API rate limits (renovate), shared.
path "deedee/data/external/github" {
  capabilities = ["read"]
}

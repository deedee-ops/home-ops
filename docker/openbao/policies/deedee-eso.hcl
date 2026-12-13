# external-secrets ClusterSecretStore "openbao": every ExternalSecret extracts deedee/kubernetes/<ns>/<app>.
# Login: JWT auth role "eso" on auth/jwt-deedee with the external-secrets ServiceAccount (see ../README.md).
path "deedee/data/kubernetes/*" {
  capabilities = ["read"]
}

# external-secrets ClusterSecretStore "openbao": every ExternalSecret extracts deedee/kubernetes/<ns>/<app>.
# Token minted by `just bootstrap resources` through the "deedee-eso" token role (see ../README.md).
path "deedee/data/kubernetes/*" {
  capabilities = ["read"]
}

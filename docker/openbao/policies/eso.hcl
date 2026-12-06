# external-secrets ClusterSecretStore "openbao": every ExternalSecret extracts deedee/kubernetes/<ns>/<app>.
# Token minted by `just bootstrap resources` through the "eso" token role (see ../README.md).
path "deedee/data/kubernetes/*" {
  capabilities = ["read"]
}

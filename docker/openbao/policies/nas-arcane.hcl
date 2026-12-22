path "deedee/data/docker/*" {
  capabilities = ["read"]
}

# UniFi gateway URL + RO/RW API keys, shared with the cluster.
path "deedee/data/external/unifi" {
  capabilities = ["read"]
}

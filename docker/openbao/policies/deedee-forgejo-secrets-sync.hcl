# forgejo-system/forgejo-secrets-sync: copies Forgejo Actions secrets to deedee/forgejo/<owner>[/<repo>].
# Login: JWT auth role "forgejo-secrets-sync" on auth/jwt-deedee with its own ServiceAccount (see ../README.md).
path "deedee/data/forgejo/*" {
  capabilities = ["create", "read", "update"]
}

path "deedee/metadata/forgejo/*" {
  capabilities = ["list"]
}

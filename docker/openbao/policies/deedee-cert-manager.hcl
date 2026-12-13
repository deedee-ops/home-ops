# cert-manager ClusterIssuers "openbao" (pki_int, role ajgon-casa) and "openbao-trusted" (pki_trusted).
# Login: JWT auth role "cert-manager" on auth/jwt-deedee with the openbao-issuer ServiceAccount (see ../README.md).
path "pki_int/sign/ajgon-casa" {
  capabilities = ["update"]
}

path "pki_trusted/sign/wildcard" {
  capabilities = ["update"]
}

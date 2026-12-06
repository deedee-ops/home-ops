# devenv VAULT_TOKEN: envconsul (deedee/talos, deedee/kubernetes), ansible (deedee/ansible/<group>),
# ups-cascade (deedee/talos). Read only - secrets are written through the OIDC admin login.
path "deedee/data/*" {
  capabilities = ["read"]
}

path "deedee/metadata/*" {
  capabilities = ["list"]
}

# `just bootstrap resources` mints the external-secrets token through the "eso" token role
path "auth/token/create/eso" {
  capabilities = ["update"]
}

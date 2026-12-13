# devenv VAULT_TOKEN: just template (deedee/talos), ansible (deedee/ansible/<group>),
# ups-cascade (deedee/talos). Read only - secrets are written through the OIDC admin login.
path "deedee/data/*" {
  capabilities = ["read"]
}

path "deedee/metadata/*" {
  capabilities = ["list"]
}

# OpenBao

## Unseal

`openbao-unsealer` checks the seal status every 5 seconds and unseals OpenBao whenever it is sealed, including after
a NAS reboot. To keep OpenBao sealed on purpose, stop it first:

```bash
docker stop openbao-unsealer
bao operator seal # needs a token with sudo on sys/seal
```

`restart: unless-stopped` keeps it stopped, also across reboots, until the next `docker compose up` of this stack.

## OIDC

```bash
bao auth enable oidc
bao auth tune -listing-visibility=unauth oidc

bao write auth/oidc/config \
  oidc_discovery_url="https://id.ajgon.casa" \
  oidc_client_id="<client id>" \
  oidc_client_secret="<client secret>" \
  default_role="oidc-default"
bao write auth/oidc/role/oidc-default \
  bound_audiences="<client id>" \
  allowed_redirect_uris="https://bao.ajgon.casa/ui/vault/auth/oidc/oidc/callback" \
  allowed_redirect_uris="https://bao.ajgon.casa/oidc/oidc/callback" \
  allowed_redirect_uris="http://localhost:8250/oidc/callback" \
  user_claim="email" \
  groups_claim="groups" \
  token_policies="default" \
  oidc_scopes="openid profile email groups"

bao policy write admin - << EOF
path "*" {
  capabilities = ["sudo","read","create","update","delete","list","patch"]
}
EOF

bao write identity/group name="oidc-admins" policies="admin" type="external"
# note the id

bao auth list
# note accessor

bao write identity/group-alias name="admins" mount_accessor="<noted accessor>" canonical_id="<noted id>"
```

## Metrics

```bash
bao policy write metrics - << EOF
path "/sys/metrics" {
  capabilities = ["read"]
}
EOF
bao token create -orphan -ttl=87600h -policy=metrics
```

## Tokens

Policies live in `policies/`, written with the OIDC admin login. One long-lived token exists besides the metrics one:

| Token | Policy | Where it lives |
| --- | --- | --- |
| devenv `VAULT_TOKEN` | `devenv` | KeePassXC (secretspec) |

```bash
# the server keeps the 768h default max_lease_ttl (config.hcl sets none): raise it for token auth only
bao auth tune -max-lease-ttl=87600h token/

bao policy write devenv docker/openbao/policies/devenv.hcl
bao token create -orphan -policy=devenv -ttl=8760h -display-name=devenv
```

## External Secrets

The ClusterSecretStore `openbao` logs in with a short-lived token of the `external-secrets` ServiceAccount, through
one `jwt` auth mount per cluster (`jwt-<cluster>`, role `eso`, policy `<cluster>-eso`; leelee's policy is not in
`policies/`). OpenBao checks the token against the cluster's service account public key, configured statically:
OpenBao never calls the cluster and the bootstrap mints nothing. The key comes from the Talos secrets
(`.cluster.serviceAccount.key` in `<cluster>/talos`), so a rebuilt cluster keeps it; write the config again only when
those secrets change. The issuer is the cluster endpoint (check with
`kubectl get --raw /.well-known/openid-configuration`).

```bash
cluster=deedee
bao policy write "$cluster-eso" "docker/openbao/policies/$cluster-eso.hcl"
bao auth enable -path="jwt-$cluster" jwt
bao write "auth/jwt-$cluster/config" bound_issuer="https://$cluster.internal:6443" \
  jwt_validation_pubkeys="$(bao kv get -mount="$cluster" -field=.cluster.serviceAccount.key talos | base64 -d |
    openssl pkey -pubout)"
bao write "auth/jwt-$cluster/role/eso" role_type=jwt user_claim=sub bound_audiences=openbao \
  bound_subject=system:serviceaccount:external-secrets:external-secrets token_policies="$cluster-eso" \
  token_ttl=15m token_max_ttl=15m
```

The cert-manager ClusterIssuers `openbao` and `openbao-trusted` log in the same way, with the `openbao-issuer`
ServiceAccount (cert-manager requests its token), on the same mount, role `cert-manager`, policy
`<cluster>-cert-manager`:

```bash
bao policy write "$cluster-cert-manager" "docker/openbao/policies/$cluster-cert-manager.hcl"
bao write "auth/jwt-$cluster/role/cert-manager" role_type=jwt user_claim=sub bound_audiences=openbao \
  bound_subject=system:serviceaccount:cert-manager:openbao-issuer token_policies="$cluster-cert-manager" \
  token_ttl=15m token_max_ttl=15m
```

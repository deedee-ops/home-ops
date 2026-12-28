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

The CronJob `forgejo-system/forgejo-secrets-sync` copies Forgejo Actions secrets to `deedee/forgejo/<owner>[/<repo>]`.
It logs in the same way with its own ServiceAccount; the policy can write there but not delete:

```bash
bao policy write "$cluster-forgejo-secrets-sync" "docker/openbao/policies/$cluster-forgejo-secrets-sync.hcl"
bao write "auth/jwt-$cluster/role/forgejo-secrets-sync" role_type=jwt user_claim=sub bound_audiences=openbao \
  bound_subject=system:serviceaccount:forgejo-system:forgejo-secrets-sync \
  token_policies="$cluster-forgejo-secrets-sync" token_ttl=15m token_max_ttl=15m
```

## Arcane pre-deploy hook

NAS stacks get their env from `deedee/docker/global` + `deedee/docker/<stack>` through Arcane's pre-deploy hook. It logs
in with the AppRole `nas-arcane`, policy `nas-arcane` (read-only on `deedee/docker/*` and the shared
`deedee/external/unifi`). Batch tokens, 5 minutes; the secret ID is only accepted from the docker network `internal`
that the hook runs on (and the NAS itself, docker-proxy connects from the gateway). The credentials sit in
`/mnt/fast/docker/arcane/secrets/bao-approle/` (in borg), owned by the hook's uid `100:1000`.

```bash
nas=ajgon@nas-k8s.internal
d=/mnt/fast/docker/arcane/secrets/bao-approle
bao auth list | grep -q '^approle/' || bao auth enable approle
bao policy write nas-arcane docker/openbao/policies/nas-arcane.hcl
bao write auth/approle/role/nas-arcane token_type=batch token_policies=nas-arcane token_ttl=5m token_max_ttl=10m \
  secret_id_bound_cidrs=172.16.4.0/24,fdd0:0:0:4::/64 token_bound_cidrs=172.16.4.0/24,fdd0:0:0:4::/64
t=$(ssh "$nas" 'mktemp -d -p /dev/shm')
bao read -field=role_id auth/approle/role/nas-arcane/role-id | ssh "$nas" "umask 077; cat > $t/role-id"
bao write -f -field=secret_id auth/approle/role/nas-arcane/secret-id | ssh "$nas" "umask 077; cat > $t/secret-id"
ssh -t "$nas" "sudo sh -c 'install -d -m 0500 -o 100 -g 1000 $d && install -m 0400 -o 100 -g 1000 $t/* $d'; rm -rf $t"
```

Rotating the secret ID: write a new one the same way, then destroy the old one (`bao list
auth/approle/role/nas-arcane/secret-id` lists accessors, `bao write
auth/approle/role/nas-arcane/secret-id-accessor/destroy secret_id_accessor=<accessor>`). If `internal` is recreated
with other subnets, update both CIDR lists on the role (and the secret ID's: write a new one).

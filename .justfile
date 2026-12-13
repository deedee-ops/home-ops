set quiet := true
set shell := ['bash', '-euo', 'pipefail', '-c']

export SECRETSPEC_PROFILE := "xoxo"
export MINIJINJA_CONFIG_FILE := justfile_dir() + "/.minijinja.toml"

# bootstrap new cluster from scratch
mod bootstrap "bootstrap"
# manage talos cluster
mod talos "talos"
# manage kubernetes cluster
mod kube "kubernetes"

[private]
default:
    just -l

[private]
log lvl msg *args:
    gum log -t rfc3339 -s -l "{{ lvl }}" "{{ msg }}" {{ args }}

# Renders a minijinja template with the keys of OpenBao secret <cluster>/<context> as environment
# variables (env, not export: keys like `.cluster.ca.crt` are no shell names).
[private]
template context file *args:
    secret="$(BAO_TOKEN="${BAO_TOKEN:-$VAULT_TOKEN}" bao kv get -mount="$CLUSTER" -format=json "{{ context }}")"; \
    mapfile -d '' vars < <(jq -j '.data.data | to_entries[] | "\(.key)=\(.value | tostring)\u0000"' <<< "$secret"); \
    env "${vars[@]}" minijinja-cli --strict "{{ file }}" {{ args }}

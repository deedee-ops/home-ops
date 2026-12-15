set default-script
set lazy
set no-exit-message
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

export SECRETSPEC_PROFILE := "xoxo"
export MINIJINJA_CONFIG_FILE := justfile_dir() + "/.minijinja.toml"

# bootstrap new cluster from scratch
mod bootstrap "bootstrap"
# manage talos cluster
mod talos "talos"
# manage kubernetes cluster
mod kube "kubernetes"
# manage NAS docker stacks
mod docker "docker"

# every module with its recipes; `just -l <module>` lists one
[default]
[private]
list:
    just --list --list-submodules

# `just log <level> <message> [<key> <value>]...`: one line on stderr; level fatal exits 1.
[positional-arguments]
[private]
log lvl msg *args:
    lvl="$1" line="$2"
    shift 2
    while (($#)); do
        value="${2-}"
        [[ -n "$value" && ! "$value" =~ [[:space:]] ]] || value="\"$value\""
        line+=" $1=$value"
        shift $(($# > 1 ? 2 : 1))
    done
    level="${lvl^^}"
    if [[ -t 2 ]]; then
        case "$lvl" in
            debug) color=90 ;;
            info) color=36 ;;
            warn) color=33 ;;
            *) color=31 ;;
        esac
        level=$'\e['"${color}m$level"$'\e[0m'
    fi
    printf '%s %s %s\n' "$(date -Iseconds)" "$level" "$line" >&2
    [[ "$lvl" != fatal ]] || exit 1

# Renders a minijinja template with the keys of OpenBao secret <cluster>/<context> as environment
# variables (env, not export: keys like `.cluster.ca.crt` are no shell names).
[private]
template context file *args:
    secret="$(BAO_TOKEN="${BAO_TOKEN:-$VAULT_TOKEN}" bao kv get -mount="$CLUSTER" -format=json "{{ context }}")"
    mapfile -d '' vars < <(jq -j '.data.data | to_entries[] | "\(.key)=\(.value | tostring)\u0000"' <<< "$secret")
    env "${vars[@]}" minijinja-cli --strict "{{ file }}" {{ args }}

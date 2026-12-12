#!/usr/bin/env bash
# Render every Talos node config with throwaway secrets and validate it.
# Real secrets come from OpenBao (just talos render-config); here `talosctl gen secrets`
# fills the same ENV keys, so this runs offline (git hook + CI).
#
# Silent on success. Errors fail only when talosctl matches the Talos version the config
# installs (UnattendedInstallConfig installer image tag). On a mismatch they are printed as
# warnings and the exit code stays 0 (prek hides them; run the script by hand to see them):
# an older talosctl rejects fields of the newer release, a newer one may accept fields the
# nodes lack.

set -euo pipefail

root="$(git rev-parse --show-toplevel)"
cd "$root"
export MINIJINJA_CONFIG_FILE="$root/.minijinja.toml"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

talosctl gen secrets -o "$tmp/secrets.yaml" > /dev/null

# machineconfig ENV key -> `talosctl gen secrets` path
declare -A map=(
  [.machine.ca.crt]=.certs.os.crt
  [.machine.ca.key]=.certs.os.key
  [.machine.token]=.trustdinfo.token
  [.cluster.id]=.cluster.id
  [.cluster.secret]=.cluster.secret
  [.cluster.token]=.secrets.bootstraptoken
  [.cluster.secretboxEncryptionSecret]=.secrets.secretboxencryptionsecret
  [.cluster.ca.crt]=.certs.k8s.crt
  [.cluster.ca.key]=.certs.k8s.key
  [.cluster.aggregatorCA.crt]=.certs.k8saggregator.crt
  [.cluster.aggregatorCA.key]=.certs.k8saggregator.key
  [.cluster.etcd.ca.crt]=.certs.etcd.crt
  [.cluster.etcd.ca.key]=.certs.etcd.key
  [.cluster.serviceAccount.key]=.certs.k8sserviceaccount.key
)
secrets=()
for key in "${!map[@]}"; do
  secrets+=("$key=$(yq -e "${map[$key]}" "$tmp/secrets.yaml")")
done

# render <template> [data file] [VAR=value...]
render() {
  local tpl="$1" data=()
  shift
  if [[ "${1:-}" == *.yaml ]]; then
    data=("$1")
    shift
  fi
  env "${secrets[@]}" "$@" minijinja-cli --strict "$tpl" "${data[@]}"
}

client="$(talosctl version --client --short | awk '$1 == "Talos" { print $2 }')"
rc=0

config=talos/machineconfig.yaml.j2
for vars in talos/*/cluster.yaml; do
  cluster_dir="$(dirname "$vars")"
  target="$(render "$config" "$vars" IS_CONTROLPLANE= |
    yq -e 'select(.kind == "UnattendedInstallConfig") | .installer.image | split(":") | .[-1]')"
  strict=1
  if [ "$client" != "$target" ]; then
    strict=0
    echo "WARNING: talosctl $client != Talos $target installed by $config ($vars);" \
      "validation errors below are warnings only. Bump talosctl in devenv.nix." >&2
  fi

  for node_tpl in "$cluster_dir"/nodes/*.yaml.j2; do
    node="$(basename "$node_tpl" .yaml.j2)"
    out="$tmp/$(basename "$cluster_dir")-$node"
    is_cp="$(render "$node_tpl" | yq -e 'select(.machine) | (.machine.type == "controlplane") // ""')"
    render "$config" "$vars" IS_CONTROLPLANE="$is_cp" > "$out-base.yaml"
    render "$node_tpl" IS_CONTROLPLANE="$is_cp" > "$out-patch.yaml"
    errors="$(
      talosctl machineconfig patch "$out-base.yaml" -p "@$out-patch.yaml" -o "$out.yaml" 2>&1 &&
        talosctl validate --mode metal --strict -c "$out.yaml" 2>&1 > /dev/null
    )" && continue
    if [ "$strict" = 1 ]; then
      echo "$cluster_dir/$node: INVALID" >&2
      rc=1
    else
      echo "WARNING: $cluster_dir/$node: invalid for talosctl $client" >&2
    fi
    echo "$errors" >&2
  done
done

exit "$rc"

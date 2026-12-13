#!/usr/bin/env bash
# Build every cluster the way Flux does - the cluster-apps entrypoint, then each Flux Kustomization
# it creates, recursively - with post-build substitution in strict mode, and validate the result
# against schemas.ajgon.casa. Needs no cluster; schemas are downloaded once and cached.
#
# usage: render-clusters.sh [cluster...]     (default: every kubernetes/clusters/*)
#   RENDER_OUT=<dir>  keep the output there (<dir>/<cluster>/<namespace>-<kustomization>.yaml)
#
# Kustomizations with postBuild.substituteFrom build without strict mode: their Secret and
# ConfigMap values exist only in the cluster.

set -euo pipefail
shopt -s nullglob

root="$(git rev-parse --show-toplevel)"
cd "$root"

cache="${XDG_CACHE_HOME:-$HOME/.cache}/home-ops/kubeconform"
mkdir -p "$cache"
out="${RENDER_OUT:-}"
if [ -z "$out" ]; then
  out="$(mktemp -d)"
  trap 'rm -rf "$out"' EXIT
fi

jobs="${RENDER_JOBS:-$(nproc)}"
flux_ks='select(.apiVersion == "kustomize.toolkit.fluxcd.io/v1" and .kind == "Kustomization")'
rc=0

# build <cluster> <Kustomization file> - build it, then every Flux Kustomization in its output
build() {
  local cluster="$1" file="$2" name ns path from strict=--strict-substitute dest errors child
  read -r name ns path from < <(yq -e '[.metadata.name, .metadata.namespace // "flux-system", .spec.path,
    (.spec.postBuild.substituteFrom != null)] | @tsv' "$file")
  [ "$from" = true ] && strict=
  dest="$out/$cluster/$ns-$name.yaml"
  if ! errors="$(flux build ks "$name" --namespace "$ns" --path "$path" --kustomization-file "$file" --in-memory-build \
    --dry-run $strict 2>&1 > "$dest")"; then
    echo "$cluster: $ns/$name: $errors" >&2
    touch "$out/.failed"
    return
  fi
  # the API server drops null fields before validating, so do the same (e.g. `${VAR:=null}`)
  yq -i 'del(.. | select(tag == "!!null"))' "$dest"
  yq -s "\"$out/$cluster/.ks/$ns-$name-\" + \$index" "$flux_ks" "$dest"
  for child in "$out/$cluster/.ks/$ns-$name"-*.yml; do
    # children run in parallel, one job per CPU
    while [ "$(jobs -rp | wc -l)" -ge "$jobs" ]; do wait -n || true; done
    build "$cluster" "$child" &
  done
  wait
}

clusters=("$@")
[ ${#clusters[@]} -gt 0 ] || mapfile -t clusters < <(ls kubernetes/clusters)

for cluster in "${clusters[@]}"; do
  mkdir -p "$out/$cluster/.ks"
  build "$cluster" "kubernetes/clusters/$cluster/bootstrap/entrypoint.yaml"
done

[ ! -e "$out/.failed" ] || exit 1

for cluster in "${clusters[@]}"; do
  if ! errors="$(kubeconform -strict -summary -cache "$cache" -ignore-missing-schemas \
    -schema-location 'https://schemas.ajgon.casa/{{.ResourceKind}}{{.KindSuffix}}.json' \
    -schema-location 'https://schemas.ajgon.casa/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
    "$out/$cluster"/*.yaml 2>&1)"; then
    echo "$cluster: schema validation failed" >&2
    echo "$errors" | grep -v '^Summary' >&2
    rc=1
  fi
done

exit "$rc"

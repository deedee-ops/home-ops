#!/usr/bin/env bash
# Build every cluster the way Flux does - the cluster-apps entrypoint, then each Flux Kustomization
# it creates, recursively - with post-build substitution in strict mode, and validate the result
# against schemas.ajgon.casa. Needs no cluster; schemas are downloaded once and cached.
#
# usage: render-clusters.sh [cluster...]     (default: every kubernetes/clusters/*)
#   RENDER_OUT=<dir>  keep the output there (<dir>/<cluster>/<namespace>-<kustomization>.yaml)
#
# Kustomizations with postBuild.substituteFrom get a placeholder for every key their Secrets and
# ConfigMaps will hold, as declared in the repo (Secret/ConfigMap data, ExternalSecret template or
# data, PocketIDOIDCClient secret keys), then build in strict mode too. When the keys can't be
# known (ExternalSecret dataFrom without a template), that Kustomization builds without strict mode.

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
  dest="$out/$cluster/$ns-$name.yaml"
  if [ "$from" = true ]; then
    # first pass without strict mode, for the children; keys() needs every other output
    strict=
    cp "$file" "$out/$cluster/.from/$ns-$name.yml"
  fi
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

# keys <cluster> <namespace> <kind> <name> - the keys the repo declares for that Secret/ConfigMap,
# one per line; fails when they can't be known
keys() {
  local found
  found="$(NS="$2" KIND="$3" NAME="$4" yq ea -N '
    select(.metadata.namespace == strenv(NS)) | (
      (select(.kind == strenv(KIND) and .metadata.name == strenv(NAME)) |
        (.data // {}) * (.stringData // {}) | keys | .[]),
      (select(strenv(KIND) == "Secret" and .kind == "ExternalSecret" and
          (.spec.target.name // .metadata.name) == strenv(NAME)) |
        select(.spec.dataFrom != null and (.spec.target.template.data == null or
          .spec.target.template.mergePolicy == "Merge")) | .metadata.name | sub("^"; "!unknown ")),
      (select(strenv(KIND) == "Secret" and .kind == "ExternalSecret" and
          (.spec.target.name // .metadata.name) == strenv(NAME)) |
        ((.spec.target.template.data // {}) | keys | .[]), (.spec.data[].secretKey)),
      (select(strenv(KIND) == "Secret" and .kind == "PocketIDOIDCClient" and
          (.spec.secret.name // (.metadata.name + "-oidc-credentials")) == strenv(NAME)) |
        .spec.secret.keys[])
    )' "$out/$1"/*.yaml)" || return 1
  # yq turns a bare string literal into output even when nothing matched, hence sub()
  [[ $'\n'"$found" != *$'\n!unknown '* ]] || return 1
  [ -z "$found" ] || printf '%s\n' "$found"
}

# strict <cluster> <Kustomization file> - build it again in strict mode, with a placeholder for
# every substituteFrom key
strict() {
  local cluster="$1" file="$2" name ns ref kind refname key errors strict_file
  read -r name ns < <(yq -e '[.metadata.name, .metadata.namespace // "flux-system"] | @tsv' "$file")
  strict_file="$out/$cluster/.from/$ns-$name.strict.yml"
  cp "$file" "$strict_file"
  while read -r kind refname; do
    if ! ref="$(keys "$cluster" "$ns" "$kind" "$refname")"; then
      echo "$cluster: $ns/$name: keys of $kind $refname unknown, built without strict mode" >&2
      return
    fi
    for key in $ref; do
      KEY="$key" yq -i '.spec.postBuild.substitute[strenv(KEY)] = "render-placeholder"' "$strict_file"
    done
  done < <(yq '.spec.postBuild.substituteFrom[] | [.kind, .name] | @tsv' "$file")
  yq -i 'del(.spec.postBuild.substituteFrom)' "$strict_file"
  if ! errors="$(flux build ks "$name" --namespace "$ns" --path "$(yq '.spec.path' "$file")" \
    --kustomization-file "$strict_file" --in-memory-build --dry-run --strict-substitute 2>&1 \
    > "$out/$cluster/$ns-$name.yaml")"; then
    echo "$cluster: $ns/$name: $errors" >&2
    touch "$out/.failed"
    return
  fi
  yq -i 'del(.. | select(tag == "!!null"))' "$out/$cluster/$ns-$name.yaml"
}

clusters=("$@")
[ ${#clusters[@]} -gt 0 ] || mapfile -t clusters < <(ls kubernetes/clusters)

for cluster in "${clusters[@]}"; do
  mkdir -p "$out/$cluster/.ks" "$out/$cluster/.from"
  build "$cluster" "kubernetes/clusters/$cluster/bootstrap/entrypoint.yaml"
  for file in "$out/$cluster/.from"/*.yml; do
    [[ "$file" == *.strict.yml ]] || strict "$cluster" "$file"
  done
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

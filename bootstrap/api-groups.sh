#!/usr/bin/env bash
# Print the API groups (one per line) used by the manifests a cluster deploys: its Flux
# Kustomizations listed in kubernetes/clusters/<cluster>/apps, their paths and their components.
# The bootstrap installs only the CRDs of these groups. CRs created by charts alone (e.g. a
# ServiceMonitor from HelmRelease values) are not seen here; such a group needs a raw manifest
# somewhere in the cluster too, or its provider must install before the chart.

set -euo pipefail

cluster="${1:?usage: api-groups.sh <cluster>}"
root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
cd "$root"

ks="$(for dir in "kubernetes/clusters/$cluster/apps"/*/; do
  kustomize build --load-restrictor LoadRestrictionsNone "$dir"
  echo "---"
done | sed "s|\${CLUSTER}|$cluster|g")"

flux_ks='select(.kind == "Kustomization" and .apiVersion == "kustomize.toolkit.fluxcd.io/v1")'

{
  echo "$ks"
  yq -N "$flux_ks | .spec.path" <<< "$ks" | sort -u | while read -r path; do
    kustomize build "$path"
    echo "---"
  done
  yq -N "$flux_ks | .spec.path as \$p | .spec.components[]? | \$p + \"/\" + ." <<< "$ks" | sort -u |
    while read -r component; do
      kustomize build "$(realpath -m "$component")"
      echo "---"
    done
} | yq -N '.apiVersion // ""' | sed -n 's|^\([^/]*\)/.*|\1|p' | sort -u

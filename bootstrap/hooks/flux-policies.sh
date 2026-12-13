#!/usr/bin/env bash
# helmfile postsync hook of the flux-instance release: apply Flux's allow policies, then the global
# default-deny egress policy (in stream order), substituted with the cluster-apps variables like
# Flux does, and owned by kustomize-controller so Flux takes them over. $1 is the release's error
# (empty on success).

set -euo pipefail

if [[ -n "${1:-}" ]]; then
  echo "flux-instance release failed, skipping its policies"
  exit 0
fi

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
vars="$(yq -e '.spec.postBuild.substitute | to_entries | .[] | "export " + .key + "=" + (.value | @sh)' \
  "$root/kubernetes/clusters/${CLUSTER:?}/bootstrap/entrypoint.yaml")"
eval "$vars"

policies="$(cat "$root/kubernetes/apps/flux-system/flux/instance/networkpolicy.yaml" \
  "$root/kubernetes/apps/flux-system/flux/operator/networkpolicy.yaml" \
  "$root/kubernetes/apps/kube-system/cilium/globalpolicy.yaml" | flux envsubst --strict)"

kubectl --context "$CLUSTER" apply --namespace=flux-system --server-side --field-manager=kustomize-controller \
  --force-conflicts -f - <<< "$policies"

#!/usr/bin/env bash
# helmfile postsync hook of the cilium release: wait for the CRDs of the cluster's Cilium resources
# (LB IP pool, BGP), then apply them (kubernetes/clusters/<cluster>/apps/kube-system/cilium), owned
# by kustomize-controller like Flux's cilium-config Kustomization. $1 is the release's error (empty on
# success): with a failed release the CRDs never come, so don't wait for them.

set -euo pipefail

if [[ -n "${1:-}" ]]; then
  echo "cilium release failed, skipping its resources"
  exit 0
fi

root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
kubectl=(kubectl --context "${CLUSTER:?}")

deadline=$((SECONDS + ${BOOTSTRAP_TIMEOUT:-1200}))
until "${kubectl[@]}" get crd ciliumloadbalancerippools.cilium.io ciliumbgpadvertisements.cilium.io \
  ciliumbgppeerconfigs.cilium.io ciliumbgpclusterconfigs.cilium.io &>/dev/null; do
  if ((SECONDS >= deadline)); then
    echo "Cilium CRDs missing after ${BOOTSTRAP_TIMEOUT:-1200}s" >&2
    exit 1
  fi
  sleep 5
done

"${kubectl[@]}" apply --namespace=kube-system --server-side --field-manager=kustomize-controller \
  --kustomize "$root/kubernetes/clusters/$CLUSTER/apps/kube-system/cilium"

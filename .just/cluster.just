# Shared by the bootstrap and talos modules. The cluster comes from $CLUSTER, which devenv sets.

export CLUSTER := env("CLUSTER")
cluster_dir := justfile_dir() + "/talos/" + CLUSTER
export TALOSCONFIG := cluster_dir + "/talosconfig"
export KUBECONFIG := cluster_dir + "/kubeconfig"

# lazy: only recipes that use them ask talosctl
controller := shell("talosctl config info -o yaml | yq -e '.endpoints[0]'")
nodes := shell("talosctl config info -o yaml | yq -e '.nodes | join(\" \")'")

# Shared by the bootstrap and talos modules. The cluster comes from $CLUSTER, which devenv sets.

export CLUSTER := env("CLUSTER")
cluster_dir := justfile_dir() + "/talos/" + CLUSTER
# admin client configs: tmpfs, filled from OpenBao by devenv (same path logic in devenv.nix enterShell);
# HOME_OPS_CONFIG_DIR overrides it (the leelee sim keeps its own next to the repo)
default_config_dir := if env("XDG_RUNTIME_DIR", "") == "" { cluster_dir } else { env("XDG_RUNTIME_DIR") + "/home-ops/" + CLUSTER }
config_dir := env("HOME_OPS_CONFIG_DIR", default_config_dir)
export TALOSCONFIG := config_dir + "/talosconfig"
export KUBECONFIG := config_dir + "/kubeconfig"

# lazy: only recipes that use them ask talosctl
controller := shell("talosctl config info -o yaml | yq -e '.endpoints[0]'")
nodes := shell("talosctl config info -o yaml | yq -e '.nodes | join(\" \")'")

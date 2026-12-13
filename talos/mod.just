import '../.just/cluster.just'

set default-list
set default-script
set lazy
set no-exit-message
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

talos_dir := source_directory()

[doc('Apply Talos config to a node')]
apply-node node *args:
    just talos render-config "{{ node }}" | talosctl -n "{{ node }}" apply-config -f /dev/stdin {{ args }}

[doc('Download Talos machine image')]
download-image version schematic=shell("just talos gen-schematic-id"):
    just log info "Downloading Talos" version "{{ version }}" schematic "{{ schematic }}"
    curl -fL --progress-bar --remove-on-error --retry 5 --retry-delay 5 --retry-all-errors \
        -o "{{ talos_dir }}/talos-{{ version }}-{{ replace_regex(schematic, '^(.{8}).*', '$1') }}.iso" \
        "https://talos.ajgon.casa/image/{{ schematic }}/v{{ version }}/metal-amd64-secureboot.iso"
    just log info "Downloaded Talos" version "{{ version }}" schematic "{{ schematic }}"

[doc('Generate schematic ID from Talos schematic')]
gen-schematic-id:
    curl -sfX POST --data-binary @<(just template talos "{{ talos_dir }}/schematic.yaml.j2") "https://talos.ajgon.casa/schematics" |
        jq -er '.id'

[confirm("Reboot node " + node + "? [y/N]")]
[doc('Reboot a node')]
reboot-node node:
    name="$(kubectl get nodes -o json | jq -er --arg n "{{ node }}" \
        '.items[] | select(.metadata.name == $n or any(.status.addresses[]; .address == $n)) | .metadata.name')"
    if [[ "$(kubectl get node "$name" -o jsonpath='{.spec.unschedulable}')" != "true" ]]; then
        kubectl cordon "$name"
        trap 'kubectl uncordon "$name"' EXIT
    fi
    talosctl -n "{{ node }}" reboot -m powercycle
    kubectl wait --for=condition=Ready "node/$name" --timeout=10m

[doc('Render Talos config for a node')]
render-config node:
    IS_CONTROLPLANE="$(just talos machine-controlplane "{{ node }}")"
    export IS_CONTROLPLANE
    talosctl machineconfig patch <(just template talos "{{ talos_dir }}/machineconfig.yaml.j2" "{{ cluster_dir }}/cluster.yaml") \
        -p @<(just template talos "{{ cluster_dir }}/nodes/{{ node }}.yaml.j2")

[doc('Renew admin client certificates (talosconfig and kubeconfig)')]
renew-certs:
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    node="{{ controller }}"
    just log info "Current talosconfig" expires "$(talosctl config info -o yaml | yq '.certNotAfter')"
    talosctl -n "$node" config new "$tmp/new" --roles os:admin --crt-ttl 8760h
    NEW="$tmp/new" yq \
        '(load(strenv(NEW)) as $n | $n.contexts[$n.context]) as $c | .contexts[.context] |= (.ca = $c.ca | .crt = $c.crt | .key = $c.key)' \
        "$TALOSCONFIG" > "$tmp/talosconfig"
    talosctl --talosconfig "$tmp/talosconfig" -n "$node" version > /dev/null
    talosctl --talosconfig "$tmp/talosconfig" config info -o yaml | yq -e '.roles[] | select(. == "os:admin")' > /dev/null
    just log info "New talosconfig works" expires "$(talosctl --talosconfig "$tmp/talosconfig" config info -o yaml | yq '.certNotAfter')"
    cp "$tmp/talosconfig" "$TALOSCONFIG"
    just bootstrap kubeconfig
    crt="$(kubectl config view --raw --minify -o jsonpath='{.users[0].user.client-certificate-data}')"
    just log info "New kubeconfig" expires "$(base64 -d <<< "$crt" | openssl x509 -noout -enddate | cut -d= -f2)"
    just log warn "Now copy the new talosconfig to OpenBao (devenv overwrites it on shell entry)" \
        path "$CLUSTER/talos" key TALOSCONFIG from "$TALOSCONFIG"

[confirm("Reset node " + node + "? [y/N]")]
[doc('Reset a node')]
reset-node node:
    talosctl -n "{{ node }}" reset --graceful=false

[confirm("Shutdown node " + node + "? [y/N]")]
[doc('Shutdown a node')]
shutdown-node node:
    talosctl -n "{{ node }}" shutdown --force

[doc('Upgrade Kubernetes version on the cluster')]
upgrade-k8s version:
    talosctl -n "{{ controller }}" upgrade-k8s --to "{{ version }}"

[doc('Upgrade Talos version on a node')]
upgrade-node node:
    talosctl -n "{{ node }}" upgrade -i "$(just talos machine-image)" -m powercycle --timeout=10m

[private]
machine-controlplane node:
    just template talos "{{ cluster_dir }}/nodes/{{ node }}.yaml.j2" | yq -e 'select(.machine) | (.machine.type == "controlplane") // ""'

[private]
machine-image:
    IS_CONTROLPLANE= just template talos "{{ talos_dir }}/machineconfig.yaml.j2" "{{ cluster_dir }}/cluster.yaml" |
        yq -e 'select(.kind == "UnattendedInstallConfig") | .installer.image'

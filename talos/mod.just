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
    boot="$(kubectl get node "$name" -o jsonpath='{.status.nodeInfo.bootID}')"
    if [[ "$(kubectl get node "$name" -o jsonpath='{.spec.unschedulable}')" != "true" ]]; then
        # an API blip must not leave the node cordoned: retry until it works (Ctrl-C gives up)
        uncordon() {
            local rc=$?
            trap - EXIT
            until kubectl uncordon "$name"; do
                just log warn "Uncordon failed, retrying" node "$name"
                sleep 5
            done
            exit "$rc"
        }
        kubectl cordon "$name"
        trap uncordon EXIT
    fi
    talosctl -n "{{ node }}" reboot -m powercycle
    # Ready alone can still be the status from before the reboot
    deadline=$((SECONDS + 600))
    until now="$(kubectl get node "$name" -o jsonpath='{.status.nodeInfo.bootID}' 2>/dev/null)" &&
        [[ -n "$now" && "$now" != "$boot" ]]; do
        ((SECONDS < deadline)) || just log fatal "Node did not come back from the reboot" node "$name"
        sleep 5
    done
    kubectl wait --for=condition=Ready "node/$name" --timeout=10m

[doc('Write an os:operator talosconfig (1y) for the desktops, for KeePassXC')]
operator-config out:
    talosctl -n "{{ controller }}" config new "{{ out }}" --roles os:operator --crt-ttl 8760h
    talosctl --talosconfig "{{ out }}" -n "{{ controller }}" version > /dev/null
    talosctl --talosconfig "{{ out }}" config info -o yaml | yq -e '.roles | (length == 1 and .[0] == "os:operator")' > /dev/null
    just log info "Operator talosconfig works" path "{{ out }}" \
        expires "$(talosctl --talosconfig "{{ out }}" config info -o yaml | yq '.certNotAfter')"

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
    just log warn "Now copy both to OpenBao (devenv overwrites them on shell entry)" \
        path "$CLUSTER/talos" TALOSCONFIG "$TALOSCONFIG" KUBECONFIG "$KUBECONFIG"

[confirm("Reset node " + node + "? [y/N]")]
[doc('Reset a node')]
reset-node node:
    talosctl -n "{{ node }}" reset --graceful=false

# Between nodes it waits (REBOOT_TIMEOUT s, default 1800) for every node Ready, every Cilium agent
# Ready, no PG/OSD/MON/MDS/slow-ops check in Ceph, every CNPG cluster healthy and no kopiur snapshot
# or restore running. Ceph noout and an Alertmanager silence (except Watchdog/InfoInhibitor) are set
# for the run; on any exit both are lifted again, and the silence expires after
# REBOOT_SILENCE_HOURS (default 2) even if that fails.
[confirm("Reboot every node of " + CLUSTER + ", one at a time? [y/N]")]
[doc('Reboot every node, one at a time, waiting for the cluster to be healthy in between')]
rolling-reboot:
    ceph=(kubectl -n rook-ceph exec deploy/rook-ceph-tools -- timeout 30 ceph)
    amtool=(kubectl -n observability exec sts/alertmanager-kube-prometheus-stack -c alertmanager --
        amtool --alertmanager.url=http://127.0.0.1:9093)
    bad='["PG_DEGRADED","PG_AVAILABILITY","PG_RECOVERY_FULL","PG_BACKFILL_FULL","OSD_DOWN","OSD_HOST_DOWN",
        "MON_DOWN","SLOW_OPS","FS_DEGRADED","MDS_ALL_DOWN"]'
    has() { [[ -n "$(kubectl api-resources --api-group="$1" -o name 2>/dev/null)" ]]; }
    has postgresql.cnpg.io && cnpg=1 || cnpg=
    has kopiur.home-operations.com && kopiur=1 || kopiur=

    silence='' noout=''
    # the toolbox or Alertmanager pod may be restarting after its node's reboot
    retry() {
        for _ in 1 2 3 4 5 6; do
            "$@" && return 0
            sleep 10
        done
        return 1
    }
    # expired now, or no longer among the active silences (lost with the Alertmanager's state)
    lift_silence() {
        local active
        "${amtool[@]}" silence expire "$silence" &>/dev/null && return 0
        active="$("${amtool[@]}" silence query --quiet 2>/dev/null)" && ! grep -qxF "$silence" <<< "$active"
    }
    restore() {
        local rc=$?
        trap - EXIT INT TERM HUP
        if [[ -n "$noout" ]]; then
            retry "${ceph[@]}" osd unset noout &>/dev/null && just log info "Ceph noout unset" ||
                just log warn "Failed to unset Ceph noout, run it by hand" command "ceph osd unset noout"
        fi
        if [[ -n "$silence" ]]; then
            retry lift_silence && just log info "Alert silence lifted" id "$silence" ||
                just log warn "Failed to lift the alert silence" id "$silence" expires "$ends"
        fi
        exit "$rc"
    }
    trap restore EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # `list <resource> <jq filter>`: namespace/name of the matching objects, comma-separated
    list() {
        kubectl get "$1" -A -o json --request-timeout=20s |
            jq -er "[.items[] | select($2) | (.metadata.namespace // \"\") + \"/\" + .metadata.name] | join(\",\")"
    }
    # runs as an `until` condition, where set -e is off: every failed query has to count as unhealthy
    healthy() {
        local out
        out="$(list nodes 'any(.status.conditions[]; .type == "Ready" and .status == "True") | not')" ||
            { reason="can't list nodes"; return 1; }
        [[ -z "$out" ]] || { reason="nodes not Ready: $out"; return 1; }
        out="$(list daemonsets '.metadata.name == "cilium" and .status.numberReady != .status.desiredNumberScheduled')" ||
            { reason="can't list daemonsets"; return 1; }
        [[ -z "$out" ]] || { reason="cilium agents not Ready"; return 1; }
        out="$("${ceph[@]}" health detail --format json 2>/dev/null |
            jq -er --argjson bad "$bad" '[.checks | keys[] | select(IN($bad[]))] | join(",")')" ||
            { reason="ceph toolbox unreachable"; return 1; }
        [[ -z "$out" ]] || { reason="ceph: $out"; return 1; }
        if [[ -n "$cnpg" ]]; then
            out="$(list clusters.postgresql.cnpg.io '.status.phase != "Cluster in healthy state"')" ||
                { reason="can't list CNPG clusters"; return 1; }
            [[ -z "$out" ]] || { reason="CNPG clusters not healthy: $out"; return 1; }
        fi
        if [[ -n "$kopiur" ]]; then
            out="$(list snapshots.kopiur.home-operations.com '.status.phase == "Running"')" ||
                { reason="can't list kopiur snapshots"; return 1; }
            [[ -z "$out" ]] || { reason="kopiur snapshots running: $out"; return 1; }
            out="$(list restores.kopiur.home-operations.com '.status.phase | IN("Resolving", "Restoring")')" ||
                { reason="can't list kopiur restores"; return 1; }
            [[ -z "$out" ]] || { reason="kopiur restores running: $out"; return 1; }
        fi
    }
    wait_healthy() {
        local deadline=$((SECONDS + ${REBOOT_TIMEOUT:-1800})) next=0 reason=''
        until healthy; do
            ((SECONDS < deadline)) || just log fatal "Cluster not healthy in time" "$@" reason "$reason"
            ((SECONDS < next)) || { just log info "Waiting for the cluster to be healthy" "$@" reason "$reason"; next=$((SECONDS + 60)); }
            sleep 10
        done
    }

    wait_healthy before "{{ nodes }}"
    if kubectl -n observability get sts alertmanager-kube-prometheus-stack >/dev/null 2>&1; then
        ends="$(date -u -d "+${REBOOT_SILENCE_HOURS:-2} hours" +%FT%TZ)"
        silence="$("${amtool[@]}" silence add 'alertname!~"Watchdog|InfoInhibitor"' --end="$ends" \
            --author="just talos rolling-reboot" --comment="rolling reboot of $CLUSTER")" && [[ -n "$silence" ]] ||
            just log fatal "Failed to silence alerts"
        just log info "Alerts silenced" id "$silence" expires "$ends"
    else
        just log warn "No Alertmanager, not silencing alerts"
    fi
    # first, so a signal right after the command still unsets it (unsetting an unset flag is harmless)
    noout=1
    "${ceph[@]}" osd set noout &>/dev/null || just log fatal "Failed to set Ceph noout"
    just log info "Ceph noout set"
    for n in {{ nodes }}; do
        wait_healthy before "$n"
        just log info "Rebooting node" node "$n"
        just --yes talos reboot-node "$n"
        wait_healthy after "$n"
    done
    just log info "Every node rebooted" nodes "{{ nodes }}"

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

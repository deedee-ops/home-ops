set positional-arguments := true
set quiet := true
set shell := ['bash', '-euo', 'pipefail', '-c']

# export CLUSTER := shell("cat " + justfile_dir() + "/.current-cluster 2> /dev/null || just cluster")
export CLUSTER := shell("echo $CLUSTER")
export TALOSCONFIG := cluster_dir + "/talosconfig"
export KUBECONFIG := cluster_dir + "/kubeconfig"
# the context `kubeconfig` writes: helm and the helmfile hooks fail on another cluster's kubeconfig
export HELM_KUBECONTEXT := CLUSTER
# seconds each wait (Kubernetes bootstrap, nodes, Cilium CRDs) may take before the stage fails
export BOOTSTRAP_TIMEOUT := env("BOOTSTRAP_TIMEOUT", "1200")
export MINIJINJA_CONFIG_FILE := justfile_dir() + "/.minijinja.toml"

bootstrap_dir := justfile_dir() + '/bootstrap'
kubernetes_dir := justfile_dir() + '/kubernetes'
talos_dir := justfile_dir() + '/talos'
cluster_dir := talos_dir + '/' + CLUSTER

kubectl_cmd := 'kubectl --kubeconfig=' + cluster_dir + '/kubeconfig'
controller_cmd := "talosctl --talosconfig=" + cluster_dir + "/talosconfig config info -o yaml | yq -e '.endpoints[0]'"
nodes_cmd := "talosctl --talosconfig=" + cluster_dir + "/talosconfig config info -o yaml | yq -e '.nodes | join (\" \")'"

[private]
default: preflight talos k8s (kubeconfig "node") wait namespaces resources crds apps kubeconfig

[doc('Check tools and OpenBao access')]
preflight:
    just log info "Running stage..." "stage" "$0"
    for t in bao flux gum helm helmfile jq kubectl kustomize minijinja-cli talosctl yq; do \
        command -v "$t" >/dev/null || just log fatal "Missing tool" "stage" "$0" "tool" "$t"; \
    done
    for v in CLUSTER VAULT_ADDR VAULT_TOKEN; do \
        [[ -n "${!v:-}" ]] || just log fatal "Missing environment variable" "stage" "$0" "var" "$v"; \
    done
    [[ -f "{{ cluster_dir }}/cluster.yaml" ]] || just log fatal "Unknown cluster" "stage" "$0" "cluster" "$CLUSTER"
    # A running cluster would get the bootstrap's minimal chart values and CRD versions until Flux
    # reverts them. BOOTSTRAP_FORCE=1 skips the check, to finish a bootstrap that stopped after Flux.
    if [[ "${BOOTSTRAP_FORCE:-}" != 1 && -f "$KUBECONFIG" ]]; then \
        if out="$(timeout 10 {{ kubectl_cmd }} get fluxinstances.fluxcd.controlplane.io -A -o name \
            --request-timeout=5s 2>&1)"; then \
            [[ -z "$out" ]] || just log fatal "Flux already runs on this cluster, refusing to bootstrap it" \
                "stage" "$0" "cluster" "$CLUSTER" "override" "BOOTSTRAP_FORCE=1"; \
        elif [[ "${out,,}" =~ "logged in"|unauthorized|forbidden ]]; then \
            just log fatal "The cluster answers but rejects the kubeconfig, can't tell whether it runs Flux" \
                "stage" "$0" "cluster" "$CLUSTER" "override" "BOOTSTRAP_FORCE=1"; \
        fi; \
    fi
    BAO_TOKEN="$VAULT_TOKEN" bao kv get -mount="$CLUSTER" talos >/dev/null || \
        just log fatal "Can't read Talos secrets from OpenBao" "stage" "$0" "path" "$CLUSTER/talos"

[doc('Install Talos')]
talos:
    just log info "Running stage..." "stage" "$0"
    for n in {{ shell(nodes_cmd) }}; do \
        if ! op=$(just talos apply-node "$n" --insecure 2>&1); then \
            if [[ "$op" == *"certificate required"* ]]; then \
                just log info "Talos already configured, skipping apply of config" "stage" "$0" "node" "$n"; \
                continue; \
            fi; \
            just log fatal "Failed to apply Talos configuration" "stage" "$0" "node" "$n" "output" "$op"; \
        fi; \
    done

[doc('Install Kubernetes')]
k8s:
    just log info "Running stage..." "stage" "$0"
    deadline=$((SECONDS + BOOTSTRAP_TIMEOUT)); \
    until op=$(talosctl -n "{{ shell(controller_cmd) }}" bootstrap 2>&1 || true) && [[ "$op" == *"AlreadyExists"* ]]; do \
        ((SECONDS < deadline)) || just log fatal "Kubernetes bootstrap timed out" "stage" "$0" "output" "$op"; \
        just log info "Kubernetes bootstrap in progress. Retrying in 5 seconds..." "stage" "$0"; \
        sleep 5; \
    done

[doc('Fetch kubeconfig')]
kubeconfig lb="cilium":
    just log info "Running stage..." "stage" "$0"
    if ! talosctl kubeconfig -n "{{ shell(controller_cmd) }}" -f --force-context-name $CLUSTER $KUBECONFIG; then \
        just log fatal "Failed to fetch kubeconfig" "stage" "$0"; \
    fi
    if [[ "{{ lb }}" == "cilium" ]]; then \
        for _ in {1..24}; do kubectl version --request-timeout=5s &>/dev/null && exit 0; sleep 5; done; \
        just log warn "Cluster endpoint unreachable (BGP route to the API VIP missing?), keeping a node address" \
            "stage" "$0" "endpoint" "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"; \
    fi; \
    if ! kubectl config set-cluster $CLUSTER --server "https://{{ shell(controller_cmd) }}:6443"; then \
        just log fatal "Failed to set kubectl cluster server address" "stage" "$0"; \
    fi

[doc('Wait for nodes to be not-ready')]
wait:
    just log info "Running stage..." "stage" "$0"
    deadline=$((SECONDS + BOOTSTRAP_TIMEOUT)); \
    expected="$(wc -w <<< "{{ shell(nodes_cmd) }}")"; \
    until [[ "$({{ kubectl_cmd }} get nodes --no-headers 2>/dev/null | wc -l)" -ge "$expected" ]]; do \
        ((SECONDS < deadline)) || just log fatal "Nodes did not register in time" "stage" "$0" "expected" "$expected"; \
        just log info "Not all nodes registered yet. Retrying in 5 seconds..." "stage" "$0" "expected" "$expected"; \
        sleep 5; \
    done; \
    if ! {{ kubectl_cmd }} wait nodes --for=condition=Ready=True --all --timeout=10s &>/dev/null; then \
        until {{ kubectl_cmd }} wait nodes --for=condition=Ready=False --all --timeout=10s &>/dev/null; do \
            ((SECONDS < deadline)) || just log fatal "Nodes did not become available in time" "stage" "$0"; \
            just log info "Nodes not available, waiting for nodes to be available. Retrying in 5 seconds..." "stage" "$0"; \
            sleep 5; \
        done \
    fi

[doc('Apply Kubernetes namespaces')]
namespaces:
    just log info "Running stage..." "stage" "$0"
    find "{{ kubernetes_dir }}/clusters/$CLUSTER/apps" -mindepth 1 -maxdepth 1 -type d | while IFS= read -r dir; do \
        if ! kustomize build --load-restrictor LoadRestrictionsNone "$dir" | yq ea -e 'select(.kind == "Namespace")' | {{ kubectl_cmd }} apply --server-side --field-manager bootstrap --force-conflicts -f -; then \
            just log fatal "Failed to apply namespace" "stage" "$0" "namespace" "$(basename "$dir")"; \
        fi; \
    done

[doc('Apply Kubernetes resources')]
resources:
    just log info "Running stage..." "stage" "$0"
    if ! ESO_VAULT_TOKEN="$(just bootstrap eso-token)"; then \
        just log fatal "Failed to get the external-secrets OpenBao token" "stage" "$0"; \
    fi; \
    export ESO_VAULT_TOKEN; \
    if ! minijinja-cli --strict "{{ bootstrap_dir }}/resources.yaml.j2" | {{ kubectl_cmd }} apply --server-side --field-manager bootstrap --force-conflicts -f -; then \
        just log fatal "Failed to apply resources" "stage" "$0"; \
    fi;

# Prints the external-secrets OpenBao token: the one in the cluster while it is valid and was minted
# from the "$CLUSTER-eso" token role, otherwise a new one from that role (docker/openbao/README.md).
[private]
eso-token:
    old="$({{ kubectl_cmd }} -n external-secrets get secret openbao-secret -o jsonpath='{.data.token}' 2>/dev/null \
        | base64 -d || true)"; \
    if [[ -n "$old" ]] && BAO_TOKEN="$old" VAULT_TOKEN="$old" bao token lookup -format=json 2>/dev/null \
        | jq -e --arg r "$CLUSTER-eso" '.data.role == $r' >/dev/null; then \
        printf '%s' "$old"; \
    else \
        just log info "Minting a new external-secrets OpenBao token" "stage" "resources" >&2; \
        bao token create -role="$CLUSTER-eso" -ttl=87600h -display-name=external-secrets -field=token; \
    fi

# Only the CRDs of API groups the cluster's manifests use (api-groups.sh); operators bring the rest.
[doc('Apply Helmfile CRDs')]
crds:
    just log info "Running stage..." "stage" "$0"
    if ! API_GROUPS="$("{{ bootstrap_dir }}/api-groups.sh" "$CLUSTER")"; then \
        just log fatal "Failed to list the cluster's API groups" "stage" "$0"; \
    fi; \
    export API_GROUPS; \
    if ! helmfile -f "{{ bootstrap_dir }}/helmfile.d/00-crds.yaml" template -q \
        | yq ea -e 'select(.kind == "CustomResourceDefinition" and (.spec.group as $g | strenv(API_GROUPS) | split("\n") | any_c(. == $g)))' \
        | {{ kubectl_cmd }} apply --server-side --field-manager bootstrap --force-conflicts -f -; then \
        just log fatal "Failed to apply crds" "stage" "$0"; \
    fi;

[doc('Apply Helmfile Apps')]
apps:
    just log info "Running stage..." "stage" "$0"
    if ! helmfile -f "{{ bootstrap_dir }}/helmfile.d/01-apps.yaml" sync --hide-notes; then \
        just log fatal "Failed to sync helmfile" "stage" "$0"; \
    fi

import '../.just/cluster.just'

set default-list
set default-script
set lazy
set no-exit-message
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

# the context `kubeconfig` writes: helm and the helmfile hooks fail on another cluster's kubeconfig
export HELM_KUBECONTEXT := CLUSTER
# seconds each wait (Kubernetes bootstrap, nodes, Cilium CRDs) may take before the stage fails
export BOOTSTRAP_TIMEOUT := env("BOOTSTRAP_TIMEOUT", "1200")

bootstrap_dir := source_directory()
kubernetes_dir := justfile_dir() + '/kubernetes'

[doc('Bootstrap the cluster end to end')]
cluster: preflight talos k8s (kubeconfig "node") wait namespaces crds apps kubeconfig

[doc('Check tools and OpenBao access')]
preflight:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    for t in bao flux helm helmfile jq kubectl kustomize minijinja-cli talosctl yq; do
        command -v "$t" >/dev/null || just log fatal "Missing tool" stage "{{ recipe_name() }}" tool "$t"
    done
    for v in CLUSTER VAULT_ADDR VAULT_TOKEN; do
        [[ -n "${!v:-}" ]] || just log fatal "Missing environment variable" stage "{{ recipe_name() }}" var "$v"
    done
    [[ -f "{{ cluster_dir }}/cluster.yaml" ]] || just log fatal "Unknown cluster" stage "{{ recipe_name() }}" cluster "$CLUSTER"
    # A running cluster would get the bootstrap's minimal chart values and CRD versions until Flux
    # reverts them. BOOTSTRAP_FORCE=1 skips the check, to finish a bootstrap that stopped after Flux.
    if [[ "${BOOTSTRAP_FORCE:-}" != 1 && -f "$KUBECONFIG" ]]; then
        if out="$(timeout 10 kubectl get fluxinstances.fluxcd.controlplane.io -A -o name --request-timeout=5s 2>&1)"; then
            [[ -z "$out" ]] || just log fatal "Flux already runs on this cluster, refusing to bootstrap it" \
                stage "{{ recipe_name() }}" cluster "$CLUSTER" override "BOOTSTRAP_FORCE=1"
        elif [[ "${out,,}" =~ "logged in"|unauthorized|forbidden ]]; then
            just log fatal "The cluster answers but rejects the kubeconfig, can't tell whether it runs Flux" \
                stage "{{ recipe_name() }}" cluster "$CLUSTER" override "BOOTSTRAP_FORCE=1"
        fi
    fi
    BAO_TOKEN="$VAULT_TOKEN" bao kv get -mount="$CLUSTER" talos >/dev/null ||
        just log fatal "Can't read Talos secrets from OpenBao" stage "{{ recipe_name() }}" path "$CLUSTER/talos"

[doc('Install Talos')]
talos:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    for n in {{ nodes }}; do
        if ! op=$(just talos apply-node "$n" --insecure 2>&1); then
            if [[ "$op" == *"certificate required"* ]]; then
                just log info "Talos already configured, skipping apply of config" stage "{{ recipe_name() }}" node "$n"
                continue
            fi
            just log fatal "Failed to apply Talos configuration" stage "{{ recipe_name() }}" node "$n" output "$op"
        fi
    done

[doc('Install Kubernetes')]
k8s:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    deadline=$((SECONDS + BOOTSTRAP_TIMEOUT))
    until op=$(talosctl -n "{{ controller }}" bootstrap 2>&1 || true) && [[ "$op" == *"AlreadyExists"* ]]; do
        ((SECONDS < deadline)) || just log fatal "Kubernetes bootstrap timed out" stage "{{ recipe_name() }}" output "$op"
        just log info "Kubernetes bootstrap in progress. Retrying in 5 seconds..." stage "{{ recipe_name() }}"
        sleep 5
    done

[doc('Fetch kubeconfig')]
kubeconfig lb="cilium":
    just log info "Running stage..." stage "{{ recipe_name() }}"
    # --force-context-name only renames when merging into an existing file, so rename it here
    tmp="$(mktemp "$KUBECONFIG.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    talosctl kubeconfig -n "{{ controller }}" -f --merge=false "$tmp" ||
        just log fatal "Failed to fetch kubeconfig" stage "{{ recipe_name() }}"
    ctx="$(kubectl --kubeconfig "$tmp" config current-context)"
    [[ "$ctx" == "$CLUSTER" ]] || kubectl --kubeconfig "$tmp" config rename-context "$ctx" "$CLUSTER" >/dev/null
    mv "$tmp" "$KUBECONFIG"
    if [[ "{{ lb }}" == "cilium" ]]; then
        for _ in {1..24}; do
            kubectl version --request-timeout=5s &>/dev/null && exit 0
            sleep 5
        done
        just log warn "Cluster endpoint unreachable (BGP route to the API VIP missing?), keeping a node address" \
            stage "{{ recipe_name() }}" endpoint "$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
    fi
    kubectl config set-cluster "$CLUSTER" --server "https://{{ controller }}:6443" ||
        just log fatal "Failed to set kubectl cluster server address" stage "{{ recipe_name() }}"

[doc('Wait for nodes to be not-ready')]
wait:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    deadline=$((SECONDS + BOOTSTRAP_TIMEOUT))
    expected="$(wc -w <<< "{{ nodes }}")"
    until [[ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l)" -ge "$expected" ]]; do
        ((SECONDS < deadline)) || just log fatal "Nodes did not register in time" stage "{{ recipe_name() }}" expected "$expected"
        just log info "Not all nodes registered yet. Retrying in 5 seconds..." stage "{{ recipe_name() }}" expected "$expected"
        sleep 5
    done
    kubectl wait nodes --for=condition=Ready=True --all --timeout=10s &>/dev/null && exit 0
    until kubectl wait nodes --for=condition=Ready=False --all --timeout=10s &>/dev/null; do
        ((SECONDS < deadline)) || just log fatal "Nodes did not become available in time" stage "{{ recipe_name() }}"
        just log info "Nodes not available, waiting for nodes to be available. Retrying in 5 seconds..." stage "{{ recipe_name() }}"
        sleep 5
    done

[doc('Apply Kubernetes namespaces')]
namespaces:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    find "{{ kubernetes_dir }}/clusters/$CLUSTER/apps" -mindepth 1 -maxdepth 1 -type d | while IFS= read -r dir; do
        kustomize build --load-restrictor LoadRestrictionsNone "$dir" | yq ea -e 'select(.kind == "Namespace")' |
            kubectl apply --server-side --field-manager bootstrap --force-conflicts -f - ||
            just log fatal "Failed to apply namespace" stage "{{ recipe_name() }}" namespace "$(basename "$dir")"
    done

# Only the CRDs of API groups the cluster's manifests use (api-groups.sh); operators bring the rest.
[doc('Apply Helmfile CRDs')]
crds:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    API_GROUPS="$("{{ bootstrap_dir }}/api-groups.sh" "$CLUSTER")" ||
        just log fatal "Failed to list the cluster's API groups" stage "{{ recipe_name() }}"
    export API_GROUPS
    helmfile -f "{{ bootstrap_dir }}/helmfile.d/00-crds.yaml.gotmpl" template -q |
        yq ea -e 'select(.kind == "CustomResourceDefinition" and (.spec.group as $g | strenv(API_GROUPS) | split("\n") | any_c(. == $g)))' |
        kubectl apply --server-side --field-manager bootstrap --force-conflicts -f - ||
        just log fatal "Failed to apply crds" stage "{{ recipe_name() }}"

[doc('Apply Helmfile Apps')]
apps:
    just log info "Running stage..." stage "{{ recipe_name() }}"
    helmfile -f "{{ bootstrap_dir }}/helmfile.d/01-apps.yaml.gotmpl" sync --hide-notes ||
        just log fatal "Failed to sync helmfile" stage "{{ recipe_name() }}"

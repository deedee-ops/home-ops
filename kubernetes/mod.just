set default-list
set default-script
set lazy
set no-exit-message
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

[doc('Open a shell on a node')]
node-shell node:
    kubectl debug node/{{ node }} -n kube-system -it --image="mirror.gcr.io/ubuntu:latest" --profile sysadmin
    kubectl delete pod -n kube-system -l app.kubernetes.io/managed-by=kubectl-debug

[doc('Remove all dead pods')]
cleanup-pods:
    kubectl delete pods --field-selector='status.phase!=Running,status.phase!=Pending' --all-namespaces

[arg('kind', pattern='es|git|hr|ks|oci', help='es, git, hr, ks or oci')]
[doc('Sync every ExternalSecret, GitRepository, HelmRelease, Kustomization or OCIRepository')]
sync kind:
    now="$(date +%s)"
    case "{{ kind }}" in
        es) resource=es annotations=("force-sync=$now") ;;
        git) resource=gitrepo annotations=("reconcile.fluxcd.io/requestedAt=$now") ;;
        hr) resource=hr annotations=("reconcile.fluxcd.io/requestedAt=$now" "reconcile.fluxcd.io/forceAt=$now") ;;
        ks) resource=ks annotations=("reconcile.fluxcd.io/requestedAt=$now") ;;
        oci) resource=ocirepo annotations=("reconcile.fluxcd.io/requestedAt=$now") ;;
    esac
    kubectl get "$resource" --no-headers -A | while read -r ns name _; do
        kubectl -n "$ns" annotate --field-manager flux-client-side-apply --overwrite "$resource" "$name" "${annotations[@]}"
    done

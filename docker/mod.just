set default-list
set default-script
set lazy
set no-exit-message
set quiet
set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

nas := env('NAS_SSH', 'ajgon@nas-k8s.internal')
arcane_compose := '/mnt/fast/docker/arcane/projects/arcane/compose.yaml'

[doc('Start or update Arcane on the NAS from the copy it synced from master (Arcane refuses to redeploy itself)')]
arcane-up:
    ssh -t "{{ nas }}" sudo docker compose -p arcane -f "{{ arcane_compose }}" up -d --wait

[doc('Create the docker network `internal` all NAS stacks join, or check its subnets (nas-arcane AppRole is bound to them)')]
network:
    create='docker network create --driver bridge --ipv6 --subnet 172.16.4.0/24 --gateway 172.16.4.1'
    create+=' --subnet fdd0:0:0:4::/64 --gateway fdd0:0:0:4::1 internal'
    check='for s in 172.16.4.0/24 fdd0:0:0:4::/64; do docker network inspect internal | grep -qF "\"Subnet\": \"$s\"" ||'
    check+=' { echo "internal has no subnet $s: recreate it by hand" >&2; exit 1; }; done; echo "internal: ok"'
    cmd="if docker network inspect internal >/dev/null 2>&1; then $check; else $create; fi"
    ssh -t "{{ nas }}" "sudo sh -c $(printf '%q' "$cmd")"

[doc('Make the Arcane GitOps syncs match docker/arcane/syncs.json; dry run unless --apply')]
[positional-arguments]
arcane-syncs *args:
    "{{ source_directory() }}/arcane/apply-syncs.sh" "$@"

[doc('Garage buckets, keys and grants: `save` keys to OpenBao, `apply [--apply]` recreates them on an empty garage (DR)')]
[positional-arguments]
garage-setup *args:
    "{{ source_directory() }}/../scripts/garage/garage-setup.sh" "$@"

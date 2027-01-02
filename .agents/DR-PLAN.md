# DR-PLAN: air-gapped disaster recovery (agent notes)

Audience: Claude only. Terse by design. Verify every "FACT" again before acting (written 2026-10-10, updated
2026-10-11 after the towonel -> tailscale migration, 2026-12-13 after the bootstrap rewrite, 2026-12-14 after the
offline-readiness rollout, 2026-12-15 two DR scenarios + Arcane compose; may be stale).

## OPEN AIRGAP ISSUES (start here; tabled 2026-12-14, reworked 2026-12-15)

Answer to "what airgap issues are left in DR-PLAN?". Everything below is open; details in section 3 (tasks) and
6 (questions). Scenario column: A = no internet, pools survive; B = fire, internet (section 0). Stages: section 2.
Work goes one task at a time, each started only after the user says so (D5 superseded, D8).

| ID | prio | issue | scen | stage |
| --- | --- | --- | --- | --- |
| T13 | MUST | TrueNAS config restore onto new hardware untested (NIC names, pool GUIDs) | A+B | A1/B2 |
| T20 | MUST | off-site kit (ISOs, config backups, bundles, seeds): list in `DR-OFFSITE.md`, nothing prepared | A+B | A0/B0 |
| T18 | MUST | git mirror on the NAS for Flux + Arcane (GitHub unreachable in A) | A | S5, S10 |
| T1 | SHOULD | seed image archives (zot, alpine, Arcane, openbao): fallback, the Docker store is on fast (Q8) | A | A3 |
| T4 | MUST | Flux/helmfile charts and the flux-operator artifact pull straight from ghcr.io etc. | A | S9-S11 |
| T5 | MUST | Flux syncs from GitHub; switchable git URL, pointed at T18's mirror in A | A | S10 |
| T23 | MUST | garage from scratch: script done (`just docker garage-setup`), drill + re-upload of the mirrors open | B | B2 |
| T16 | SHOULD | UniFi console backup onto new/wiped gear: cross-model restore + offline setup untested | A+B | A2/B1 |
| T21 | MUST | new-hardware checklist per node / NAS / UniFi device (MACs, NIC names, disks) | B | B0-S7 |
| T15 | SHOULD | no local time source: fresh offline cluster runs on RTC, Ceph clock skew | A | S7+ |
| T7 | MUST | one-off cache warm right before a DR / rehearsal (method in T7) | A | before |
| T9 | SHOULD | drills: offline DR on leelee, TrueNAS VM config restore, UniFi `.unf` restore | A+B | - |
| T10 | COULD | LE cert offline (mostly moot, LAN on envoy-internal) | A | S11 |
| T11 | MUST | human runbook, last | A+B | - |
| T17 | COULD | running cluster (not DR): source-controller restart during an outage loses all artifacts | - | - |

Open questions: none (Q7-Q10 answered 2026-12-15). Done: T3, T8 (2026-12-14), T12, T22 (2026-12-15), T2 (2026-12-22,
branch `claude/nas-zot-cache`), T14 (2027-01-01). Dropped: T19 (2027-01-01). Unavoidable
internet: section 5.

## 0. Goal / scope

- GOAL (user, 2026-12-15): rebuild the whole homelab (NAS + cluster `deedee`) in two DR scenarios, planned as
  one: each scenario has its own entry path (A0-A3, B0-B3) and both meet at the shared chain S4+ (section 2).
  - A "no internet": everything is wiped (TrueNAS boot disk, Docker, nodes, maybe the UniFi config) EXCEPT the
    pools `fast` and `tank`, which survive complete (incl. `fast/cache/oci`, `fast/registry`, garage data,
    `/mnt/fast/docker`, `/mnt/fast/backups`). No internet until the end.
  - B "fire": nothing on site survives, internet works. All hardware is replaced: UniFi again (maybe newer models:
    10G switch, Dream gateway), TrueNAS NAS and nodes with new CPUs/NICs/disks. State comes from borg (BorgBase) and
    KeePassXC. Same architecture: pools `fast` + `tank`, same VLANs, same IPs.
  - out of scope: nothing survives AND no internet (unrecoverable). Pools survive WITH internet = subset of both.
- what comes back from where:

| item | A | B |
| --- | --- | --- |
| TrueNAS config (`deedee/scripts` cron -> `/mnt/fast/backups/truenas`) | fast | borg |
| UniFi `.unifi` + `.unf` (`deedee/scripts` cron -> `/mnt/fast/backups/unifi`) | fast | borg |
| `/mnt/fast/docker` (openbao, Arcane incl. secrets, tailscale state...) | fast | borg |
| zot-registry images (`fast/registry`, in-house builds) | fast | lost; rebuilt by Forgejo CI after S11 |
| zot-cache (`fast/cache/oci`), ncps | fast | lost; refill from upstream |
| garage (`DATA_S3_DIR`: meta + data, not in borg) | fast | empty garage (T23) + `backup-homelab-archive`, `states` from `/mnt/fast/backups/s3` |
| PVCs (kopiur) | kopiur repos on garage | `backup-homelab-archive` (rebuildable caches are not backed up) |
| CNPG DBs | barman (`databases` bucket on garage) | pg_dump SQL only (D14), manual restore |
| `tank` | complete | borg, restored LAST (D14) |
| repos | liadtop clone, kit bundles | GitHub: home-ops, nixlab mirror; Forgejo repos return with its PVC |

- bootstrap machine = liadtop (D9). In B rebuilt from nixlab (GitHub mirror `deedee-ops/nixlab`): nixos-anywhere,
  then `nix run .#secrets -- push liadtop`; every host decrypts with its own age key (`<host>/ageKey` in KeePassXC;
  only host `work` still uses its SSH host key, also in KeePassXC). nixlab `nix-settings.nix` lists ONLY
  `nix.ajgon.casa` (mkForce): until ncps is back pass `--option substituters https://cache.nixos.org --option
  trusted-public-keys cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=` (T14).
- secrets: KeePassXC holds every DR secret and is always available (several clouds + pendrives). Checklist in
  `DR-OFFSITE.md`.
- the borg repo with private data (~400G) is not part of this plan.
- NON-GOAL: keeping a running cluster alive during an internet outage (different problem; see 9.DROPPED). Done
  separately 2026-12-14 (offline-readiness: nodes, NAS and gateway DNS cut off, running cluster survived; notes
  in claude-meta `done/home-ops--offline-readiness.md`).
- STATUS: see OPEN AIRGAP ISSUES at the top. Done: T3, T8, a one-off cache warm (T7, D6) on 2026-12-14; Arcane
  compose + secrets in OpenBao (T12, D12) on 2026-12-15. Ask user before starting any task.

## 1. Current state (FACTS, verified 2026-10-10, rechecked 2026-12-13)

### 1.1 zot (done, committed in 3e06d881)

- `docker/zot/compose.yaml`: services `zot-secrets` (alpine init), `zot-registry`, `zot-cache`; shared `x-zot` anchor.
- image `ghcr.io/project-zot/zot:v2.1.24@sha256:d8e10654...`; binary is `/usr/local/bin/zot-linux-amd64`
  (published image != repo Dockerfile; no HEALTHCHECK in image -> set in compose). Config must be `.yaml` ext.
- `zot-registry`: `registry.${ROOT_DOMAIN}` via traefik; OIDC (Pocket ID, client in
  `kubernetes/apps/security/pocket-id/clients/pocketidoidcclient.yaml` name `zot`), apikey=true, anonymous read,
  group `admins` = rw. Local storage on dataset `fast/registry` (ZFS snapshots only, NOT in borg: every image has a
  recipe and is rebuilt on loss; since 2026-12, was S3 bucket `zot` rootdir `/registry`; meta.db copied over).
  retention: deleteUntagged; `talos/**` (not `talos/schematic`) drops tags not pulled/pushed for 120d, other repos
  keep every tag.
- `zot-cache`: NAS port `5010`, anonymous read-only (accessControl, no users; push/delete 401). Local storage on
  dataset `fast/cache/oci` (no snapshots, no backup, refquota 100G; since 2026-12, was S3 bucket `zot` rootdir
  `/cache`). on-demand sync, 10 upstreams (docker.io, codeberg.org, code.forgejo.org, data.forgejo.org, ghcr.io,
  gsoci.azurecr.io, mirror.gcr.io, quay.io, registry.erwanleboucher.dev, registry.k8s.io),
  `content: prefix "**" destination /<host>`. `http.compat: [docker2s2]` required. No `sync.downloadDir`
  (only needed with remote storage; staging lives in the repo dirs).
- cache retention (current, T8): keepTags `mostRecentlyPulledCount: 3`; keepUntagged `mostRecentlyPulledCount: 3` +
  `pulledWithin: 168h`; retention delay 24h; gcInterval 24h, gcDelay 1h.
- Both zot instances use local storage now: dedupe = hardlinks, `cache.db` is rebuildable. `meta.db` (registry)
  holds users' API keys (CI, talos-factory push): on loss re-create them in the UI and update the CI and
  talos-factory secrets.
- `${DATA_DOCKER_DIR}/zot/secret` is backed up; `/mnt/fast/registry` is not (rebuild images from their recipes).
- Talos mirrors (`talos/deedee/cluster.yaml` `registryMirrors`, rendered by `talos/machineconfig.yaml.j2`):
  10x `RegistryMirrorConfig` `url: http://nas-k8s.internal:5010/v2/<host>`, `overridePath: true`, NO `skipFallback`
  (removed 2026-12-14, see next bullet).
- Node pull chain (since 2026-12-14): Spegel -> zot-cache -> upstream. Spegel (`kube-system/spegel` HelmRelease +
  `bootstrap/helmfile.d/values/spegel.yaml`) runs `prependExisting: true` with explicit `mirroredRegistries` (the
  10 above + registry.ajgon.casa). Before that zot-cache got NO node traffic at all: Spegel moved the Talos
  hosts.toml files to `_backup` and wrote only `_default`, and with `skipFallback: true` Talos writes the mirror as
  root `server =` (no `[host]` table), which Spegel cannot prepend to. Until Spegel runs (bootstrap), the Talos
  config alone sends pulls to zot-cache. Check: Spegel `configuration` init log says "prepending to existing
  containerd mirror configuration" per registry. Gotcha in section 7.
- First full warm 2026-12-14 (T7 method): 164/164 mirrored running images fully cached, 162 repos.
- talos-factory pushes to `zot-registry:5000` using `DOCKER_CONFIG=/docker` written by `talos-factory-secrets`
  (env `REGISTRY_USERNAME`, `REGISTRY_API_KEY`). Core artifacts still pulled direct from ghcr.io (user decision,
  see 8.D2).
- Old `docker/registry`, `docker/registry-cache` removed from repo. Garage buckets `registry`, `cache` may still exist
  (user handles cleanup; do not touch).

### 1.2 zot behaviour notes (source-verified, zot v2.1.22, clone at /tmp/zotsrc may be gone)

- tag GET with on-demand sync: always contacts upstream first unless `manifestCheckInterval`; on sync error falls back
  to local copy (`pkg/api/routes.go:2893-2965`). Digest GET: local first, sync only on miss.
- `/v2/<repo>/tags/list` = LOCAL ONLY, never upstream (`routes.go` ListTags ~L384). Anything that discovers versions by
  listing tags through the cache only sees cached tags.
- on-demand sync stores digest-pinned pulls UNTAGGED (containerd sends digest only for `tag@sha256`).
- on-demand = sparse index: index root + only requested children. Pre-warm must request platform child
  (e.g. `crane manifest --platform linux/amd64`), not just index.
- periodic sync requires BOTH `pollInterval` and non-empty `content` (`pkg/extensions/extension_sync.go:48`).
- retention: rules OR'ed; empty patterns = all tags; no keepTags => keep all tags; untagged w/o stats => kept.
  metaDB pull stats only exist when retention/search/auth enabled.
- legacy cosign `.sig` tags re-sync every periodic pass (bug: compares tag-name digest vs sig digest). Harmless noise.
- docker hub upstream: `https://registry-1.docker.io`; containerd adds `library/` itself.
- miss with upstream unreachable (2026-12-14 offline test): stream sync hangs ~40s, then HTTP 500. Offline, only
  cached content is usable.
- KNOWN ISSUE K1 (observed 2026-10-10 15:00Z): COLD PULL TIMEOUT. On-demand sync is synchronous: zot answers the child
  manifest GET only after the full image is downloaded to `downloadDir` AND pushed to S3. Large images exceed
  containerd "timeout awaiting response headers" -> `ErrImagePull` (DeadlineExceeded).
  - example: `ghcr.io/bjw-s-labs/forgejo-runner:ubuntu-24.04@sha256:8b7a25c7...` (amd64 child `sha256:4978da80...`):
    download 15:00:29->15:00:52, S3 push ->15:02:11 (~1m40s); node pulls failed 15:00:59 / 15:01:01; forgejo runner
    task pods deleted by runner (jobs failed).
  - self-heals: sync completes in background, next pull served from cache. Was `skipFallback: true` => no upstream
    fallback (since 2026-12-14 containerd falls back to upstream). Small images stay under timeout.
  - regression vs old distribution proxy (it streamed blobs while caching).
  - NOT fixable via Talos (containerd response-header timeout not exposed in RegistryMirrorConfig).
  - MITIGATED 2026-11-11 (branch `claude/zot-stream-sync`): zot v2.1.23 `stream: true` on every sync registry
    serves the upstream manifest at once and streams blobs while syncing; `http.writeTimeout: 30m` covers slow blobs.
    containerd's 30s `ResponseHeaderTimeout` is hard-coded (containerd 2.3 `core/remotes/docker/registry.go`).
    An upstream reset mid-blob still gives `ErrImagePull` (truncated body), but slow cold pulls stay in Pulling.
    T7 is still useful (warm before DR / before kubelet pulls).
  - `onDemandInBackground: true` only turns timeout into fast 404 -> same retry outcome; not a fix.
  - mitigation: pre-warm (T7). The slow S3 push to garage (~80s vs ~23s download) is gone since zot-cache moved
    to local storage (2026-12); re-measure before investigating further.
  - DR impact HIGH: fresh cluster => every pull goes through zot; any image missing from cache = guaranteed first-pull
    failure + backoff. Also measure serving latency of cached images at bootstrap scale (T9).

### 1.3 Inventory (snapshot 2026-12-14; regenerate before implementing)

- running cluster images (by imageID): 173 distinct. by registry: ghcr.io 92, docker.io 26 (explicit + implicit),
  quay.io 23, registry.k8s.io 17, registry.ajgon.casa 9, mirror.gcr.io 2, gsoci.azurecr.io 1, code.forgejo.org 1,
  data.forgejo.org 1, registry.erwanleboucher.dev 1. All mirrored except registry.ajgon.casa (local, Spegel only).
- repos with >1 version running simultaneously (e.g. `csi-node-driver-registrar`, `prometheus-config-reloader`):
  retention keeps 3 per repo (T8). The mitmproxy coredns sidecar is pinned to the coredns chart's appVersion
  (Renovate rule matches by `matchDepNames`: `registryAliases` rewrites mirror.gcr.io in packageName).
- Flux: 108 HelmReleases, ALL via `OCIRepository`. URLs by host: ghcr.io 102, quay.io 3, code.forgejo.org 1,
  gsoci.azurecr.io 1, mirror.gcr.io 1. No HelmRepository, no Bucket. Flux source-controller pulls directly
  (containerd mirrors DO NOT apply). Offline (2026-12-14): OCIRepositories go not-Ready, HelmReleases stay Ready on
  the cached chart; Kustomizations use `wait: false` + explicit `healthChecks` where needed, so none hangs on a
  failing OCIRepository (`wait: true` would). On a fresh cluster there is no cached chart (T4).
- Flux GitRepository: `https://github.com/deedee-ops/home-ops` (only one).
- FluxInstance: `distribution.artifact: oci://ghcr.io/controlplaneio-fluxcd/flux-operator-manifests:v0.65.0`,
  `distribution.registry: ghcr.io/fluxcd`. source-controller storage = emptyDir.
- bootstrap charts (`bootstrap/helmfile.d/00-crds.yaml.gotmpl`, `01-apps.yaml.gotmpl`; chart URL + version read
  from the app's OCIRepository), all direct OCI:
  envoy-gateway (mirror.gcr.io), external-dns, external-secrets, grafana-operator, kopiur, kube-prometheus-stack,
  coredns, spegel, flux-operator, flux-instance (ghcr.io), silence-operator (gsoci.azurecr.io), trust-manager,
  cilium, cert-manager (quay.io).
- bootstrap flow (`just bootstrap cluster`, rewritten 2026-12-12, rehearsed end to end on test cluster `leelee`):
  preflight (tools, `CLUSTER`/`VAULT_ADDR`/`VAULT_TOKEN`, reads `$CLUSTER/talos` from OpenBao, refuses a cluster
  that already runs Flux unless `BOOTSTRAP_FORCE=1`) -> talos apply ->
  talosctl bootstrap -> kubeconfig (node address) -> wait (all nodes registered) -> namespaces -> crds
  (helmfile template | only CRDs of API groups from `bootstrap/api-groups.sh <cluster>` | apply) -> apps
  (helmfile sync; own minimal values in `bootstrap/helmfile.d/values/`, Flux replaces them from the HelmReleases)
  -> kubeconfig (API VIP; if unreachable for 2 min, e.g. no BGP session to UniFi yet, keeps a node address).
- bootstrap needs NAS (OpenBao) at S6 already: preflight reads it from the box running `just`,
  external-secrets logs in with its ServiceAccount (JWT auth `jwt-<cluster>`, key from `<cluster>/talos`). In the
  cluster, the cilium default-deny egress (`globalpolicy.yaml`, applied by the flux-instance hook) reaches the NAS
  only at `NAS_IP` (entrypoint substitute).
- secrets: ClusterSecretStore `openbao` (vault provider, `https://${VAULT_HOST}`, `bao.ajgon.casa` on NAS) => local.
  Per-cluster substitutes in `kubernetes/clusters/<cluster>/bootstrap/entrypoint.yaml`: `NAS_IP`, `CEPH_CIDR`,
  `VAULT_HOST`, `VPS_IP`, `ROOT_DOMAIN`, `CA_BUNDLE`.
- ClusterIssuers: `openbao` (local vault), `letsencrypt-production` (ACME, internet). LE used by
  `kubernetes/apps/network/envoy-gateway/certificate.yaml` (+ clusterissuer file), envoy-external only. Every route
  used on the LAN is on envoy-internal (openbao cert); public apps used on the LAN attach to both gateways
  (2026-12-14). external-dns-unifi reads only envoy-internal, external-dns-cloudflare only envoy-external.
- Talos discovery (since 2026-12-14): self-hosted `docker/talos-discovery` (siderolabs discovery-service, stateless,
  no volume) behind traefik-nas at `talos.ajgon.casa`, path prefix `/sidero.discovery.server.Cluster/` (shares the
  host with talos-factory). Set per cluster by `discoveryEndpoint` in `talos/<c>/cluster.yaml`; the template default
  is `https://discovery.talos.dev/` (internet). Without it nodes still form etcd/k8s; KubePrism loses peer
  endpoints.
- iPXE: NAS `docker/tftpd` serves `config/ipxe.efi` + `config/boot.ipxe` (chains matchbox) from git. `ipxe.efi` is
  built and signed (Secure Boot db key, Forgejo secret `SECUREBOOT_KEY`) by `scripts/netboot/ipxe.sh` in the netboot
  workflow, master only, when the input hash in `config/ipxe.efi.inputs` changes; the bot commits the result. Pinned
  upstream commit (bumped by hand), TRUST = homelab CA only, TLS >= 1.2, no native USB HCDs (NUC8 keyboard). Source
  is fetched from GitHub at build time: offline, the committed binary keeps working, it just can't be rebuilt.
- Talos boot: matchbox profile -> `docker/matchbox/config/assets/talos-nuc-12.ipxe` `set talos_schematic` +
  `set talos_version` (renovate) -> `https://pxe.ajgon.casa/talos/<schematic>/<ver>/boot.ipxe` (factory PXE script
  with the UKI URL rewritten) + `metal-amd64-secureboot-uki.efi` (144 MB, cmdline baked in, factory-signed).
  Mirrored by `scripts/netboot/talos.sh` in `.forgejo/workflows/netboot.yaml` (also on `renovate/**` pushes, so
  a bump is mirrored before merge); keeps 3 versions per schematic. Same bucket, no Secure Boot, `default.ipxe`:
  Alpine (debug), NixOS installer (nixlab), Proxmox VE/PBS + TrueNAS installers (`scripts/netboot/{proxmox,truenas}.sh`,
  signed ISOs, ~2x ISO size of RAM to boot: needed to reinstall proxmox.internal / pbs.internal / the NAS offline).
  installer: `talos/machineconfig.yaml.j2` `installer.image`
  `talos.ajgon.casa/installer-secureboot/<schematic>:v1.14.8` (factory, but served offline from its zot cache).
  schematic `3158c22eb3c614983204dc3033adff59b8e0de7cafc71c9d7aca10f69f84e43c`.
- zot-registry already holds `talos/images/installer-secureboot/<schematic>:<ver>`, `talos/images/metal-installer/...`,
  `talos/cache`, `talos/schematic` (synced from old registry).
- talos-factory (`ghcr.io/siderolabs/image-factory:v1.9.0`, source read 2026-12-21): the version list (tags of
  `siderolabs/imager` on ghcr.io) expires every 15 min and a failed refresh fails the request.
  - installer manifests: zot cache hit -> redirect to `registry.ajgon.casa` WITHOUT a version check, so they work
    offline while the factory + zot run. zot holds installer-secureboot v1.13.0..v1.14.8.
  - PXE script + UKI: always validate the version and fetch extension lists/images (memory + tmpfs) before the
    `talos/cache` lookup -> NOT served offline. Hence the pxe bucket copy.
- tuppr 0.5.16: target installer = the node's current `installer.image` with the tag swapped to
  `spec.talos.version`, so the first pull of a new version goes through the factory (built + cached online).
  Gap between merging a bump and tuppr pulling it accepted (user 2026-12-21): older cached installers remain.
- NAS compose images (non-zot, non-garage): ghcr.io (arcane manager, borgmatic, ncps, openbao, image-factory,
  discovery-service, socket-proxy, traefik-to-unifi, tailscale, hf-mirror), docker.io implicit (alpine, docker,
  python, garage-ui), quay.io (matchbox, node-exporter, smartctl-exporter), public.ecr.aws (traefik),
  registry.gitlab.com (tftpd), registry.${ROOT_DOMAIN} (cameras).
- NAS docker daemon: `Mirrors: null`, insecure CIDRs `127.0.0.0/8`, `::1/128` => `localhost:5010` works over http
  with NO daemon change. Only docker.io supports daemon `registry-mirrors`.
- VPS (mandark) stacks: `traefik-vps`, `rustdesk`, both deployed by ansible (`docker_compose_stacks`).
  Everything else under `docker/` runs on the NAS.
- Renovate: `.renovate/homeOpsBase.json5` has `registryAliases: {"mirror.gcr.io": "docker.io"}` and customManager
  regex `oci://(?<depName>[^:]+):(?<currentValue>\S+)`. flux/kubernetes managers scan `*.yaml(.j2)`.
- borgmatic (`docker/borgmatic/config/homelab.yaml`): sources `/mnt/fast/backups`, `/mnt/fast/docker`;
  `exclude_if_present: .nobackup`; repos on BorgBase (EU+US) = INTERNET to restore. Since branch
  `claude/borgmatic-docker-snapshot`, `/mnt/fast/docker` is read from a read-only snapshot that `deedee/scripts`
  `backup/checksum generate --snapshot` (NAS cron 14:00) mounts at `/mnt/fast/.backup-view/mnt/fast/docker`;
  archive paths unchanged. borgmatic stays unprivileged and refuses a missing or >2 h old view; its `/mnt/fast` bind
  must stay `rslave` to see each day's mount (binds of `/` are forced to rslave by Docker anyway).

### 1.4 Remote access + public ingress (tailnet, since 2026-10-11)

- NOT part of the air-gapped bootstrap (needs internet by definition); restore after S11. Towonel/WireGuard are gone.
- Tailscale SaaS, managed in `opentofu/tailscale.tf` (policy, DNS, settings, node keys). OAuth client tag
  `tag:provisioner` owns `tag:router` + `tag:edge` (client can mint keys only for its exact tag set or owned tags).
- Login: Pocket-ID OIDC (`id.${ROOT_DOMAIN}`, public backend-only route) + break-glass passkey.
- Tailnet Lock ON, signing nodes liadtop + nas, NOT manageable by tofu/API. New nodes need a key pre-signed on a
  signing node: `tofu output -raw tailscale_<node>_auth_key | xargs tailscale lock sign`. Disablement secrets
  offline (KeePassXC + offline copy).
- NAS: `docker/tailscale` (host network) = subnet router `192.168.42.0/24`, `192.168.2.0/24` + exit node,
  `tag:router`. State `/mnt/fast/docker/tailscale` IS in borg -> restored NAS keeps its identity, no new key needed.
- Second router: `tailgate` (PVE VM 200, 192.168.2.20, ansible group `tailscale_router`), same routes
  and exit node, failover by Tailscale. Only VLAN 2, so it needs none of the host routes below. Rebuild: ansible
  README, `tailscale`. Not needed for the bootstrap.
- NAS host routes: `ip route replace 192.168.42.{20,30,31,35,53,69}/32 via 192.168.2.1` (2026-12-13; `.36` frps
  and `.37` gaming left out on purpose). Since 2026-12-15 a Post Init script from Forgejo `deedee/scripts`
  (`truenas/routes`, env `/mnt/fast/backups/secrets/truenas-routes.env`: LB IPs in `BGP_ROUTE_IPS`; PVE `.18` and
  PBS `.19` in `DIRECT_ROUTE_IPS`, via the gateway only for tailnet traffic, never put them in the BGP list: PBS
  loses its S3 datastore on the NAS, 2026-12-24); until the user
  switches the Post Init command, still the old one-liner in the TrueNAS config.
  Required, see gotcha in section 7. Without them the subnet router cannot reach any LB IP.
- mandark (DO VPS, ansible `site.yaml`): tailscale role (`tag:edge`, accept-routes, no DNS, peer relay UDP 40000, ssh
  only over the tailnet: day-zero run against the public IP, later runs from a tailnet device with `-e
  vps_host=mandark`; LAN hosts off the tailnet jump through the NAS (`ssh mandark-nas` = ProxyJump nas -> 100.113.15.15,
  needs TrueNAS SSH "Allow TCP Port Forwarding"); break-glass = DO Recovery Console), `traefik-vps` = pure L4: `:443`
  TLS passthrough + PROXY v2 -> `192.168.42.31:8443` over the tailnet, `:80` redirect. RustDesk hbbs/hbbr there too
  (keypair in OpenBao `deedee/ansible/vps`). Policy: `tag:edge` may reach only `192.168.42.31:tcp/8443` (policy
  `tests` enforce it).
- envoy-external has two HTTPS ports on purpose: `:8443` (`https-proxy`, `https-id-proxy`) requires the PROXY v2
  header and is only for traefik; `:443` takes no PROXY header and serves LAN clients that hit `.31` directly (UniFi
  DNS resolves external-only hosts to `.31`). One port with an optional header let any LAN client forge its address.
- Public DNS: `external.${ROOT_DOMAIN}` A -> VPS from
  `kubernetes/apps/network/external-dns-cloudflare/dnsendpoint.yaml`
  (`VPS_IP` in `kubernetes/clusters/deedee/bootstrap/entrypoint.yaml`); `mandark`/`relay` records in tofu.
- Flux GitHub webhook comes in through this path; with ingress down Flux falls back to its 1h poll.
- rebuild order (with internet): tofu apply -> restore NAS (tailscale state from borg) + boot routes -> ansible on
  mandark (signed key in vault) -> cluster. Full mandark rebuild steps: `ansible/README.md` (tailscale role).

### 1.5 Arcane (compose since 2026-12-15, home-ops 359adc710 + c8fd355e8)

- `docker/arcane/compose.yaml`: container `arcane`, image `ghcr.io/getarcaneapp/manager:v3.3.1@sha256:b5cb7e14...`,
  data `/mnt/fast/docker/arcane` -> `/app/data` (in borg: `arcane.db`, `projects/<stack>/` incl. rendered `.env`,
  `secrets/encryption-key`, `secrets/bao-approle/`). The TrueNAS app `ix-arcane` is gone (user deletes it).
- GitOps remote: repo entry `deedee-ops` = `https://github.com/deedee-ops/home-ops`, branch `master`, 18 syncs in
  `docker/arcane/syncs.json`, applied by `just docker arcane-syncs [--apply]` (`ARCANE_API_KEY` from secretspec).
  Offline the syncs fail, but deploys from the local `projects/` copies work.
- Arcane refuses to redeploy itself: `just docker arcane-up` = `docker compose -p arcane -f
  /mnt/fast/docker/arcane/projects/arcane/compose.yaml up -d` over ssh (the copy Arcane synced from master).
- stack env: pre-deploy hook (`docker/<stack>/predeploy.sh` -> `docker/arcane/hooks/bao-env.sh`) logs in with
  AppRole `nas-arcane` (secret ID bound to the `internal` network CIDRs 172.16.4.0/24 + fdd0:0:0:4::/64, T22) and
  writes `.env` from OpenBao `deedee/docker/global` + `deedee/docker/<stack>`. Runner image =
  `ARCANE_LIFECYCLE_DEFAULT_RUNNER_IMAGE` = the openbao image. Setup: `docker/openbao/README.md`.
- first tier, no hook, local `.env` only (OpenBao holds the source copy): `zot`, `openbao` (`UNSEAL_KEY`),
  `arcane`. All 15 other stacks deploy through the hook (since 2026-12-15).
- a NAS stack DEPLOY (not a restart) needs OpenBao up; running containers keep their rendered `.env`.
- fresh Arcane DB (none of A/B expects one, the DB is on fast/in borg): repo entry `deedee-ops`,
  `secrets/encryption-key`, `secrets/bao-approle/`, first-tier `.env`, then `just docker arcane-syncs --apply`.
- login: Pocket ID OIDC (in-cluster, not available before S11) + a local break-glass account (Q7, KeePassXC). The
  API key works without a UI login.

## 2. Target DR bootstrap chain

```text
scenario A (no internet, pools survive)
A0 liadtop: devenv toolchain offline [T14]; off-site kit at hand (ISOs) [T20]
A1 TrueNAS from ISO; import fast + tank; restore the config backup from /mnt/fast/backups/truenas [T13]
A2 UniFi if wiped: restore the gateway/switch config from /mnt/fast/backups/unifi; until then a factory-reset gateway is one
   flat network, reach the NAS on a DHCP or static address [T16]
A3 Docker on the apps pool; `just docker network` [T22]; docker load seeds from tank [T1] (unless the store survived, Q8)

scenario B (fire, internet)
B0 new hardware; KeePassXC + kit; liadtop rebuilt from nixlab GitHub mirror with cache.nixos.org [T14]
B1 UniFi: set up the new gateway, restore the Network backup (from borg, on liadtop), adopt devices [T16, T21]
B2 TrueNAS install; restore config [T13]; pools fast + tank (new disks, same names); borg restore of
   /mnt/fast/docker + /mnt/fast/backups first, tank last [D14]; garage rebuilt + mirrored buckets uploaded [T23]
B3 Docker on the apps pool; `just docker network` [T22]; images come from the internet

shared (A and B)
S4 zot by hand, openbao (unsealer), Arcane by hand (`just docker arcane-up`) [1.5, T12]
S5 Arcane deploys the rest from `projects/` (hook env from OpenBao); A: images [T2], git mirror [T18]
S6 traefik-nas, matchbox, talos-factory, talos-discovery up (from S5)
S7 PXE boot nodes: kernel from matchbox static assets     [T6]; clocks without NTP [T15]; B: checklist [T21]
S8 talos apply; installer from registry.ajgon.casa        [T6]; core images via mirrors [T3]
S9 bootstrap helmfile charts via zot-cache                [T4a]
S10 flux-instance: manifests artifact via zot-cache       [T4c]; sync source: A mirror [T18, T5], B GitHub
S11 flux apps: charts via zot-cache [T4b], images via mirrors [T3], kopiur restores PVCs (mover images cached [T7]);
    DBs: A barman from garage, B pg_dump by hand (`kubernetes/components/pgbackup/README.md`)
S12 internet-only leftovers: tailscale/mandark (1.4), LE cert, in-house images via Forgejo CI (B), tank (B)
```

In B the internet is up, so the A-only tasks (T1, T2, T4-T7, T18) don't apply there; zot-cache simply refills.

## 3. Tasks

Format: ID | priority | deps | what | how | acceptance | risks.

### T1 bootstrap image archives (MUST)

- deps: none. Scenario A only (B pulls from the internet).
- user 2026-12-22: probably not needed (A: the Docker store on `fast` survives; B: internet), kept as SHOULD
  for now. Only matters if the Q8 store reuse fails in the drill.
- what: offline copies of images that cannot come from zot-cache: zot, alpine (`*-secrets` inits), Arcane
  (`ghcr.io/getarcaneapp/manager@sha256:b5cb7e14...`), openbao (stack, unsealer and hook runner). Everything else
  comes through zot-cache (T2).
- Q8: the Docker store (TrueNAS data-root `/mnt/.ix-apps/docker`) is dataset `fast/ix-apps/docker`, so it
  survives in A. If the reinstalled TrueNAS reuses `fast/ix-apps` (Apps -> pool `fast`), every image is still
  local and T1 is only a fallback (prio lowered to SHOULD). VERIFY the reuse in the TrueNAS VM drill (T9). Not in
  borg, so B pulls from the internet. Leftovers in `fast/ix-apps` (old TrueNAS tailscale app, catalog) are not
  the store; don't destroy `fast/ix-apps` itself.
- where (D11): on tank, plus the off-site kit (T20) for "A with liadtop gone". Small enough -> also in borg.
- how: scheduled job / borgmatic `before_backup` hook on NAS: `docker save <img@digest> | zstd > /mnt/tank/...
  /bootstrap-images/<name>.tar.zst`; keep only current digests (read from the compose files). Runbook:
  `docker load`.
- accept: archives exist, refreshed after image bumps, restore tested with `docker load` on a clean host.
- risks: docker socket access needed (socket-proxy is read-only for me; job must run on NAS with rw socket).

### T2 NAS compose images through zot-cache (DONE 2026-12-22, branch `claude/nas-zot-cache`)

- NAS `image:` refs are `localhost:5010/<host>/<repo>:tag@sha256` (zot-cache on the host port; the daemon treats
  `127.0.0.0/8` as insecure, so http works with no daemon change). Hosts: ghcr.io, quay.io, registry.gitlab.com
  (new zot upstream), mirror.gcr.io.
- public.ecr.aws is NOT mirrored (user 2026-12-22: it was only a Docker Hub rate-limit dodge): its
  `docker/library/*` images and the bare docker.io ones (garage, garage-ui) go through
  `localhost:5010/mirror.gcr.io/` (same index digests, checked). Repo-wide (k8s, first tier, VPS too) every Docker
  Hub ref is `mirror.gcr.io/...` since 2026-12-22 (no Hub rate limits; Talos + Spegel + zot mirror it).
- excluded: first tier `zot`, `openbao`, `arcane` (incl. `ARCANE_LIFECYCLE_DEFAULT_RUNNER_IMAGE`, same ref as
  `docker/openbao`) -> T1; VPS `traefik-vps`, `rustdesk`; `cameras` (registry.ajgon.casa). garage is included:
  zot no longer stores on garage (local ZFS since 2026-12-12).
- renovate: `registryAliases` `localhost:5010/<host>` -> upstream in `.renovate/homeOpsBase.json5`
  (`localhost:5010/mirror.gcr.io` -> docker.io). Verified with a local lookup: packageName resolves upstream,
  `matchPackageNames` rules (ncps, hf-mirror) still match; branch names carry the `localhost-5010-` prefix.
- risk (accepted): zot-cache down = NAS stack pulls fail; running containers and restarts are unaffected.

### T3 mirrors for unmirrored cluster registries (DONE 2026-12-14)

- DONE for the cluster: code.forgejo.org, data.forgejo.org, registry.erwanleboucher.dev in zot `cache.yaml`, Talos
  `registryMirrors` and Spegel `mirroredRegistries`, WITHOUT `skipFallback` (1.1). registry.gitlab.com and
  public.ecr.aws (NAS only) belong to T2. Original plan below.
- deps: none.
- what: add to `cache.yaml` sync registries + `talos/<cluster>/cluster.yaml` registryMirrors for:
  code.forgejo.org, data.forgejo.org, registry.erwanleboucher.dev (+ registry.gitlab.com, public.ecr.aws for T2).
  Same pattern: `destination: /<host>`, `url: http://nas-k8s.internal:5010/v2/<host>`, `overridePath: true`,
  `skipFallback: true`.
- check: each upstream supports anonymous pull + docker2s2.
- accept: `zot verify` ok; on a node `crictl pull <img>` succeeds and zot-cache logs show sync for new host.
- risks: skipFallback=true => if a new upstream misbehaves through zot, pulls fail with no fallback. Roll out
  one node first.

### T4 charts + flux artifacts through zot-cache (MUST)

- T4a bootstrap: the helmfiles read `chart:` from the OCIRepositories, so T4b's URL rewrite covers them too;
  helmfile/helm needs plain-http: helm `--plain-http` (helm >=3.13) via helmfile `args`/repository settings. VERIFY.
- T4b apps: all `OCIRepository.spec.url` -> `oci://nas-k8s.internal:5010/<host>/...` + `spec.insecure: true`.
  Mechanical rewrite of ~215 files (generate list via `rg -l "kind: OCIRepository"`). Consider a Flux Kustomization
  patch instead? (JSON6902 cannot regex-rewrite URLs; per-file edit is the realistic path.)
- T4c FluxInstance: `distribution.artifact` -> cache URL. Check flux-operator supports insecure/plain-http artifact
  pulls (option? annotation?). VERIFY in flux-operator docs/source. `distribution.registry: ghcr.io/fluxcd` = image
  prefix -> handled by containerd mirrors, leave.
- renovate: extend customManager regex to strip cache prefix, e.g.
  `oci://(?:nas-k8s\.internal:5010/)?(?<depName>[^:]+):(?<currentValue>\S+)`; flux manager handles
  OCIRepository natively -> needs registryAliases `"nas-k8s.internal:5010/ghcr.io": "ghcr.io"` etc. VERIFY flux
  manager honours aliases.
- cosign/`spec.verify`: currently 0 OCIRepositories use verify (checked) -> no issue.
- accept: all OCIRepositories Ready with cache URLs; renovate dashboard still lists chart updates.
- note: Flux polls each OCIRepository every interval -> keeps chart pull stats fresh (good for retention).

### T5 local git source for Flux (MUST for full air-gap)

- DECIDED 2026-12-15 (Q4, D13): neither A nor B below. Flux stays on kind `GitRepository`; A points it at the git
  mirror on the NAS (T18). Work left here: make the sync URL a per-cluster substitute (like `GIT_BRANCH`) in BOTH
  files listed under "sync today", default GitHub. Kind stays, so the `sourceRef` GAP below does not apply.
  Old options kept for reference.
- option A (runbook only, preferred first): at DR time from local clone:
  `flux push artifact oci://registry.ajgon.casa/home-ops:<sha> --path=. --source=... --revision=...` (repo root:
  every Kustomization path is `./kubernetes/...`; `--path=./kubernetes` would drop that prefix)
  then point flux-instance sync to kind OCIRepository in BOTH `bootstrap/helmfile.d/values/flux-instance.yaml`
  (bootstrap) and `kubernetes/apps/flux-system/flux/instance/helmrelease.yaml` (Flux takes over from the bootstrap
  values within minutes and would switch back to git). `ref` comes from substitute `GIT_BRANCH` of the
  flux-instance Kustomization (`kubernetes/apps/flux-system/flux/ks.yaml`, patched per cluster in
  `kubernetes/clusters/<cluster>/apps/flux-system/kustomization.yaml`), read by
  `values/flux-instance-sync.yaml.gotmpl`.
  Needs API key (zot-registry auth for push).
- option B (permanent): CI (forgejo/github action) pushes artifact on every commit; flux-instance switchable via var.
- sync today: kind GitRepository, url hardcoded in both files above, `ref: refs/heads/${GIT_BRANCH}`,
  `path: kubernetes/clusters/<cluster>/bootstrap`. Option B could make kind/url substitutes like `GIT_BRANCH`.
- GAP: the entrypoint and every app Kustomization (`kubernetes/apps/*/*/ks.yaml`, 124 in deedee) use
  `sourceRef: {kind: GitRepository, name: flux-system}`. With sync kind OCIRepository they all point at nothing.
  Needs a `sourceRef.kind` patch in the entrypoint's child patches (substitute, like the HelmRelease defaults) or a
  mechanical rewrite. VERIFY first.
- accept: cluster reconciles from OCI artifact with github.com unreachable.

### T6 Talos boot without talos-factory (MUST; DONE 2027-01-01)

- DONE: blossom booted Talos from the pxe bucket with talos-factory stopped (Secure Boot on, TPM unlocked the disk, no
  reinstall). Boot only, by the user's choice: an install without the factory was not tried on a real node.
- The first try failed: only the onboard port (I225-V) can PXE boot, and it sat on the Ceph network (VLAN 41: no DHCP
  boot options, no route to the NAS). Since 2027-01-01 the onboard port is the node network (VLAN 42) on all three nodes
  and the second port (I226-V) is Ceph. Keep it that way on new hardware: the PXE port goes to the k8s switch.
- A node with Talos on its disk boots as itself over PXE, it does not enter maintenance mode.
- The plan below is the original one.

- what:
  - PXE: download current secure-boot PXE assets (UKI/kernel+initramfs for schematic `3158c22e...` v1.14.8) into
    matchbox assets (backed up); change `talos-nuc-12.ipxe` L39 to `https://matchbox.ajgon.casa/assets/...`.
    Check secureboot chain: what exactly `/pxe/.../metal-amd64-secureboot` returns (UKI? ipxe script?).
  - installer: `talos/machineconfig.yaml.j2` `installer.image` ->
    `registry.ajgon.casa/talos/images/installer-secureboot/<schematic>:<ver>`
    (exists in zot-registry, anonymous read). Check where tuppr takes the installer ref from (1.3).
  - renovate: `.renovate/talosFactory.json5` tracks factory refs -> update rules for new path. READ it first.
- alt: test whether factory serves cached assets offline (block egress) — if yes, keep factory, skip rewrite.
- accept: node PXE boots + installs with talos-factory stopped.
- risks: version bumps now need assets refresh step (automate: renovate post-upgrade or just recipe).

### T7 cache warming (one-off, D6; was a CronJob MUST)

- D6 (2026-12-14): no periodic job. New versions pass through zot on rollout, retention keeps 3 per repo. Warm
  once before a DR/rehearsal and after cache loss. Done 2026-12-14: for every running imageID GET the manifest,
  the `linux/amd64` child and EVERY blob (full GET, body discarded; HEAD does not sync) via
  `http://nas-k8s.internal:5010/v2/<host>/<repo>/...`, 4 parallel, ~40 min. Big images can time out at 300s on
  the child manifest (still syncing) and pass on retry. Then a coverage pass (manifest GET + blob HEAD).
- Original plan below (still valid as the list of what to warm, kopiur mover images included).

- why MUST: K1 (cold pull timeout) breaks first pull of every large uncached image, today and in DR.
- also warm on change: run warm for new refs right after renovate bumps merge (e.g. CronJob more often, or
  Flux-notification/webhook trigger) so new versions are cached before kubelet pulls them.

- what: daily in-cluster CronJob: collect image refs from Deployments/StatefulSets/DaemonSets/CronJobs/Jobs templates
  (incl. replicas=0), Talos core images (kubelet, kube-*, from machineconfig), kopiur mover images (find in kopiur
  config/HelmRelease values — CRITICAL for PVC restore), NAS compose images (from repo or a ConfigMap generated in
  repo), bootstrap chart refs. For each: GET index + `linux/amd64` child via `nas-k8s.internal:5010/<host>/...`
  (crane/regctl `--insecure`). Charts: pull chart manifest.
- effect: fills cache for never-repulled images (IfNotPresent) + refreshes pull stats -> retention keeps in-use set.
- RBAC: list workloads cluster-wide (read-only ClusterRole).
- accept: after run, zot-cache catalog contains every running image; spot-check with `crane digest`.

### T8 relax cache retention (DONE 2026-12-14: keep 3 tags, untagged 3 within 168h; no pulledWithin on tags)

- `docker/zot/config/cache.yaml`: keepTags `mostRecentlyPulledCount: 3` + `pulledWithin: 720h`;
  keepUntagged same. Rationale: NAS+cluster share repos at different versions; multi-version repos (1.3).
- user originally chose "keep 1 most recent tag" -> CONFIRM change with user.

### T9 offline drill (SHOULD)

- 2026-12-15: one drill per scenario on the claude box: A = leelee from wiped VMs with github.com and the
  upstream registries blocked; B = the restore steps from borg. Plus a TrueNAS VM restoring the config backup onto
  different virtual NICs/disks (T13) and the UniFi Network app in Docker restoring the backup (T16).

- run zot-cache with upstreams unreachable (e.g. temporary compose override with bogus DNS / network without egress)
  and test: tag pull falls back to local, digest pull served, timing acceptable. Measure bootstrap-scale latency.
- test cluster `leelee` (3 QEMU Talos VMs on the claude box, `kubernetes/clusters/leelee`, `talos/leelee`) is the
  rehearsal ground: Flux was all-Ready ~14 min after a full `just bootstrap cluster` from wiped VMs (2026-12-12). NAS is
  firewalled out there, so a drill only needs the zot-cache reachable instead.
- consider `manifestCheckInterval` only if timings bad (note: in-memory, resets on restart). Every
  sync registry has `manifestCheckInterval: 24h`.
- 2026-12-14: offline tests of the RUNNING cluster (phase 1 nodes without internet, phase 2 + NAS, phase 3 gateway
  DNS dead) passed; not a DR drill (cache was cold then, nothing was pulled). Findings: claude-meta
  `done/home-ops--offline-readiness.md`.

### T10 TLS without internet (COULD)

- `letsencrypt-production` cannot issue offline. Options: back up envoy-gateway certificate secret (kopiur/borg?),
  or temporary switch to `openbao` issuer during DR. Document in runbook.
- Mostly moot since 2026-12-14: LAN traffic uses envoy-internal (openbao); the LE cert only serves the public
  path (VPS -> envoy-external), which needs internet anyway.

### T12 Arcane offline / bootstrap path (MUST, added 2026-12-14; DONE 2026-12-15)

- DONE 2026-12-15 (D12): Arcane runs from compose, stack env comes from OpenBao, syncs live in git; facts in 1.5,
  DR order in section 2 (S4-S5). (a) Arcane has a local break-glass account (Q7). (b) and (c): the
  first tier starts by hand from `projects/`, images from T1 (A) or the internet (B). Offline git sync = T18.
  Original text below.
- facts (2026-12-14): Arcane = TrueNAS app `ix-arcane` (`ghcr.io/getarcaneapp/manager`, v3.3.1 on 2026-12-14), data
  `/mnt/fast/docker/arcane` -> `/app/data` (in borg: per-stack env/secrets live there, README: "instance specific
  options are configured directly in Arcane"). Login via Pocket ID OIDC (client `arcane` in
  `apps/security/pocket-id/clients/`) = in-cluster -> unavailable until S11. GitOps sync remote unknown (Q2; not
  in its logs): GitHub = internet, Forgejo = in-cluster; both unavailable at S5.
- what: (a) a local admin / break-glass login for Arcane (Q7); (b) a manual path for S4-S6 stacks (zot, garage,
  openbao, traefik-nas, matchbox, talos-factory, talos-discovery): `docker compose up` from a local repo clone with
  the env Arcane holds (export it, or document where it sits in Arcane's DB); (c) the Arcane app itself needs its
  image (TrueNAS catalog / ghcr.io) -> T1 archive or T2.
- accept: S4-S6 stacks start on a NAS with no internet and no cluster.

### T13 TrueNAS config backup (MUST, added 2026-12-14)

- 2026-12-15 (Q6 answered): a user script already writes the TrueNAS config to `/mnt/fast/backups/truenas` (in
  borg); `ix-arcane` is gone (1.5). What is left:
  - since 2026-12-15 the backup scripts live in Forgejo `deedee/scripts` (`truenas/backup`, `unifi/backup`;
    clone at `/mnt/fast/scripts`, env files in `/mnt/fast/backups/secrets`, TrueNAS cron jobs run them as root).
    The `.tar` = config DB + secret seed + root SSH keys; restore: System -> Advanced Settings -> Manage
    Configuration -> Upload File. B: `/mnt/fast/scripts` is not in borg and Forgejo is in-cluster -> the cron
    jobs fail until the repo is cloned again after S11 (backups only, not needed for the restore).
  - restore onto NEW hardware (B) or a fresh install (A) is untested. Expected (verify in a drill): users, groups,
    SSH keys, cron and init/shutdown scripts, services, certificates and cloud credentials come back; shares and
    snapshot/replication tasks work if pool and dataset names are the same; the network config (interface names,
    `bond1` members) breaks on new NICs -> fix from the console menu; the stale pool entries (old GUIDs) must be
    exported WITHOUT "delete shares/tasks" before creating the new pools with the same names. Order matters.
  - the ISO must be the same or a newer TrueNAS version than the one that wrote the backup (kit, T20).
  - drill: TrueNAS VM with virtual disks on the claude box (T9).
  - 2026-12-16: the backup itself is proven readable from BorgBase (`deedee/scripts` `borg/verify`, quarterly on the
    laptop: homelab eu round trip 14/14 OK incl. the TrueNAS `.tar` config DB). The restore drill above is still open.
  - the LB host-route boot script: in git since 2026-12-15 (`deedee/scripts` `truenas/routes`, 1.4). B: the clone
    is gone and Forgejo is reached through these routes -> run the `ip route replace` lines by hand once.
  - the Docker network `internal`: T22.
- gap (2026-12-14): S1 = fresh TrueNAS install + borg restore. Nothing in the repo or plan restores the TrueNAS config:
  pools/datasets + properties (refquota, snapshots), NFS exports for k8s, shares, users, TrueNAS apps (`ix-arcane`),
  UPS service (NUT client, by hand: `ansible/README.md`), SSH settings ("Allow TCP Port Forwarding"), and the boot
  script with the LB /32 host routes (1.4, not in git).
- what: TrueNAS config export (System -> General -> Manage Configuration -> Download, WITH secret seed) on a
  schedule into a backed-up dir (Q6: does one exist?), and/or document the by-hand settings; put the host-route
  script in git (docker/ or ansible) so it can't be lost.
- accept: a reinstalled NAS gets its config back from a backup without the internet.

### T14 bootstrap toolchain offline (MUST, added 2026-12-14; DONE 2027-01-01)

- DONE: on liadtop `devenv shell` starts with networking off and talosctl, helmfile, flux, kubectl and just run
  (user). Holds as long as the shell was entered online after the last `devenv.lock` change. B: the switch to
  cache.nixos.org is in nixlab `modules/hosts/claude/RESTORE.md`, step 1.

- gap: talosctl/helmfile/helm/flux/kubectl/just come from devenv (nix). The only substituter on the claude box is
  `nix.ajgon.casa` (ncps on the NAS), a pull-through of cache.nixos.org: offline only already-cached paths work
  (2026-12-14 a `nix shell` fetch hung during the outage test). Laptop setup to check the same way.
- what: keep a GC-rooted, built devenv profile on the bootstrap machine (and/or ensure the devenv closure stays in
  ncps; ncps eviction is off today), refresh it after `devenv.lock` changes. Verify `devenv shell` works with
  networking off.
- accept: `just bootstrap cluster` toolchain starts on a machine with no internet.
- 2026-12-15: the bootstrap machine is liadtop (D9). A: devenv profile GC-rooted and built on liadtop, checked
  with networking off. B: liadtop rebuilt from the nixlab GitHub mirror; nix needs the cache.nixos.org override
  from section 0 until ncps runs again (S5).

### T15 time source offline (SHOULD, added 2026-12-14)

- gap: Talos uses its default `time.cloudflare.com` (NTS); no LAN NTP server found. Fresh offline nodes run on
  RTC; Ceph `MON_CLOCK_SKEW` at 0.05 s; Talos may wait for time sync at boot (verify). Same risk in long outages.
- tracked in claude-meta `pending/home-ops--ntp-local-time-source.md` (all findings; user has own ideas).

### T16 UniFi config + static DNS (SHOULD, added 2026-12-14)

- gap: bootstrap needs `nas-k8s.internal`, `bao`/`talos`/`registry`/`s3.ajgon.casa` etc. to resolve: static UniFi
  records (NAS names by hand; cluster names by external-dns-unifi later). Gateway is not authoritative for unknown
  local names (forwards upstream). Also the BGP peer config for Cilium and DHCP reservations live only in UniFi.
- what: confirm UniFi auto-backup exists and is stored off the gateway (local copy, not cloud-only); keep an
  inventory of static records needed before the cluster runs (unifi-audit baseline has them).
- accept: replaced gateway restores DNS/BGP/DHCP without the internet.
- 2026-12-15: a user script writes the UniFi backup to `/mnt/fast/backups/unifi` (in borg).
  Q9: it was the console backup only. Since 2026-12-15 `deedee/scripts` `unifi/backup` saves both: the UniFi OS
  console backup (`.unifi`, all apps + system) and the Network app backup (`.unf`, the portable one); it needs a
  local UniFi OS account (no UI.com SSO/MFA). Restore: Settings -> Control Plane -> Backups -> Restore. A fresh
  console's setup wizard takes only `.unifi`; a `.unf` goes in after setup, on the same or a newer Network
  version. Expected for new models (B; verify which file restores): site-wide
  objects carry over (networks/VLANs, DHCP + reservations, Wi-Fi, firewall zones/policies, NAT, port profiles,
  BGP, local DNS); per-device settings do not (adoption, port overrides, AP radios, device names/IPs, gateway
  WAN/port mapping). The unifi-audit baseline is the by-hand fallback. A: check the gateway can be set up offline
  (local account, no UI.com login). Drill: UniFi Network app in Docker on the claude box with the backup (T9).
  2026-12-16: `borg/verify` (quarterly) restores the backups from BorgBase and checks the `.unf` (decrypts, every
  member gunzips, `db-config` parses; Network 11.1.61 OK). The restore drill is still open.

### T17 running cluster: source-controller restart during an outage (COULD, not DR, added 2026-12-14)

- source-controller storage is emptyDir: a restart during an internet outage loses every artifact (GitRepository,
  all OCIRepositories) -> nothing reconciles until the internet is back; deployed workloads keep running.
  Untested in the 2026-12-14 outage tests. Fix candidate = 9.DROPPED (PVC); revisit only if outages matter.

### T18 git mirror on the NAS (MUST for A, added 2026-12-15)

- why: in A GitHub is unreachable, so Flux (T5) and Arcane's syncs have no source. Arcane can still deploy what
  is in `projects/`, but no new commit lands. D13: option C, chosen over an OCI artifact (T5).
- what: a small git server stack on the NAS (deployed by Arcane, so it comes back in S5), periodic pull mirror of
  GitHub `deedee-ops/home-ops` and `deedee-ops/nixlab`, served through traefik-nas (openbao cert, works offline).
  In A, liadtop pushes its clone there first if it is newer.
- switch in A: Flux sync URL substitute (T5) and Arcane repo entry `deedee-ops` URL (API/UI). GitHub stays the
  everyday source (webhook, no mirror lag). B doesn't need the mirror early: GitHub is up.
- open: which server (plain `git http-backend` behind traefik, soft-serve, ...) -> design when started.
- accept: with github.com blocked, Flux on leelee reconciles from the mirror and an Arcane sync pulls from it.

### T19 copy of config backups on liadtop (SHOULD, added 2026-12-15; DROPPED 2027-01-01)

- DROPPED (user): glue for nothing. B restores both from borg (keys in KeePassXC); in A the pools survive, so a fresh TrueNAS
  imports `fast` first and both backups are there. Restore order in A is therefore TrueNAS, then UniFi.

- why: in A, a wiped gateway (one flat network, no VLANs) or a wiped TrueNAS must be restored before the NAS is
  reachable, so `/mnt/fast/backups/{unifi,truenas}` alone is too late.
- was: nixlab systemd timer on liadtop, rsync of the latest UniFi + TrueNAS config backups from the NAS over ssh.
  The off-site disk (T20) holds an older copy.
- accept: liadtop holds backups no older than the timer interval; restore works from that copy in the drills.

### T20 off-site kit (MUST, added 2026-12-15)

- what: the user keeps a disk/pendrive off site, refreshed quarterly (calendar reminder, D10). Contents and refresh
  steps: `.agents/DR-OFFSITE.md` (written for the user). KeePassXC is already everywhere; the kit lists what must be
  in it.
- A copy of the kit lives on tank (D11); the ISOs and config backups are also needed BEFORE the NAS is up, so they
  are on liadtop and the disk too.
- accept: the disk exists, `git bundle verify` passes, ISOs boot.

### T21 new-hardware checklist (MUST for B, added 2026-12-15)

- D15: no hardware-agnostic config; a per-device checklist in the runbook (T11) instead.
- nodes: MAC addresses (matchbox groups/profiles), NIC names and install disk in `talos/<cluster>/` node config,
  BIOS settings (secure boot keys, PXE). NAS: NIC names + `bond1` members (T13), pool layout on new disks.
  UniFi: adopt, port overrides/profiles per port, AP radios, gateway WAN port (T16).
- accept: checklist exists and was walked once against the current hardware (every item has a value today).

### T22 docker network `internal` in git (MUST, added 2026-12-15; DONE 2026-12-15)

- DONE: `just docker network` (`docker/mod.just`) creates `internal` over ssh + sudo, or checks that both subnets
  are there and fails if not (tested against a local Docker: create, rerun, wrong subnets).

- gap: every NAS stack joins the external network `internal`, created by hand; nothing in git creates it
  (ansible creates networks only on the VPS). Its subnets are load-bearing: AppRole `nas-arcane` binds secret ID
  and tokens to 172.16.4.0/24 + fdd0:0:0:4::/64, `ARCANE_TRUSTED_PROXIES` uses them. A fresh Docker without
  exactly these subnets -> every hook login fails -> no stack deploys (S5).
- flags (Q10, from `docker network inspect` 2026-12-15): `docker network create --driver bridge --ipv6
  --subnet 172.16.4.0/24 --gateway 172.16.4.1 --subnet fdd0:0:0:4::/64 --gateway fdd0:0:0:4::1 internal`
  (not internal, not attachable, no other options).
- what: put the creation in git (e.g. `just docker network`, idempotent).
- accept: on a clean Docker host the recipe creates `internal` with the same subnets/gateway/IPv6 settings.

### T23 garage from scratch (MUST for B, added 2026-12-15; script 2027-01-02, not yet used in a drill)

- facts: garage keeps meta AND data in `DATA_S3_DIR` (`docker/garage/config/garage.toml`, `replication_factor =
  1`), which is not in borg. In B garage starts empty. A: not needed, garage survives on fast.
- `scripts/garage/garage.json` = layout, buckets, website/CORS, grants. Keys (id + secret) = OpenBao
  `deedee/garage-keys`, written by `just docker garage-setup save` (run it after EVERY key change, or the restored key
  won't match its consumers). Keep `garage.json` in step by hand; `just docker garage-setup apply` (dry run) on the
  live garage shows drift.
- B order: OpenBao + traefik up -> garage up -> `just docker garage-setup apply --apply` -> upload the two mirrors from
  `/mnt/fast/backups/s3` (key `admin`) -> fill `pxe` by hand BEFORE the nodes boot (`scripts/netboot/talos.sh` from
  liadtop with the `pxe` key, needs talos-factory): Forgejo CI, which normally does it, is in the cluster.
- don't run `s3/backup` (TrueNAS cron) before the uploads are complete and checked: it deletes local files that are
  missing in the bucket (its guard only catches an empty bucket). In B it can't run until `/mnt/fast/scripts` is cloned.

| bucket | content | in borg | after a fire |
| --- | --- | --- | --- |
| `backup-homelab` | hourly kopiur backups of everything, incl. immich (fast local recovery) | no | empty |
| `backup-homelab-archive` | kopiur backups of what can't be rebuilt | yes | upload |
| `databases` | CNPG barman WAL + base backups | no | empty, DBs from pg_dump (D14) |
| `proxmox` | PBS datastores `persistent` (in borg, nothing in it now) + `ephemeral` (NAS only) | partly | empty |
| `pxe` | netboot assets | no | rebuilt (talos by hand, rest by CI) |
| `states` | tofu state | yes | upload |
| `wikijs` | wiki assets, reproducible (user 2027-01-02) | no | empty |

- tested 2027-01-02 with local garage v2.6.0 + OpenBao containers: save -> wiped garage -> apply gives identical ids,
  secrets, grants, website and CORS settings. Open: kopiur lists the snapshots of the re-uploaded archive (drill).

### T11 runbook (MUST, last)

- write `DR-RUNBOOK.md` (human readable) from section 2 + task outputs: exact commands, order, secrets needed
  (openbao unseal key, VAULT_TOKEN, zot API key, `ARCANE_API_KEY`, first-tier env), verification per step. Two
  entry paths (A0-A3, B0-B3) + the shared chain; the T21 checklist; borg restore steps for B.

## 4. Priority order

T13 -> T23 -> T20 -> T18 -> T2 -> T1 -> T4 -> T5 -> T16 -> T21 -> T15 -> T9 -> T10 -> T11;
T7 (one-off warm) right before the DR/rehearsal; T17 only if running-cluster outages matter.
T3, T8 done 2026-12-14, T12, T22 2026-12-15, T6, T14 2027-01-01; T19 dropped.
Small, both-scenario items first; the A-only cache work after.

## 5. Unavoidable internet (document, do not solve unless asked)

- BorgBase restore: only scenario B needs it, and B has internet by definition. A has the pools (Q5).
- TrueNAS install media: off-site kit + liadtop (T20).
- LE certs (T10 mitigates).
- new talos-factory builds (8.D2).
- app runtime downloads; nix paths not in ncps (T14 for the bootstrap toolchain).
- Tailscale control plane + DigitalOcean VPS: remote access and public ingress (1.4). Not needed for the LAN
  bootstrap itself.

## 6. Open questions (ask user)

- Q1: ANSWERED - see VPS stacks in section 1.
- Q2: ANSWERED 2026-12-15 - GitHub `deedee-ops/home-ops` (1.5); offline path = T18.
- Q3: ANSWERED 2026-12-14 - yes, keep 3 (T8 done).
- Q4: ANSWERED 2026-12-15 - neither: git mirror on the NAS (T18, D13).
- Q5: ANSWERED 2026-12-15 - not needed: A keeps the pools, B has internet.
- Q6: ANSWERED 2026-12-15 - user script -> `/mnt/fast/backups/truenas` (in borg) (T13).
- Q7: ANSWERED 2026-12-15 - Arcane has a local break-glass account (T12).
- Q8: ANSWERED 2026-12-15 - `fast/ix-apps` (Docker store `fast/ix-apps/docker`); reuse after a reinstall still
  to verify (T1, T9).
- Q9: ANSWERED 2026-12-15 - full console backup `.unifi` (T16).
- Q10: ANSWERED 2026-12-15 - flags in T22.

## 7. Gotchas from zot rollout (avoid repeating)

- bind-mount dirs auto-created by docker are root-owned; zot runs 1000:1000 -> pre-create + chown (sync downloadDir
  failed silently with permission denied while container reported healthy).
- zot config extension decides parser (YAML must be `.yaml`).
- `docker compose` not available in sandbox; validate compose with `yq 'explode(.)'`; validate zot config with
  extracted binary `zot verify` (crane export image, path `usr/local/bin/zot-linux-amd64`).
- sandbox cannot reach `*.ajgon.casa` over HTTPS; docker access = logs/inspect only (read-only socket proxy).
- markdown/yaml line limit 120 (`.markdownlint.yaml`, `.yamllint`).
- Talos `CRIConfigController` rewrites `/etc/cri/conf.d/hosts` on every registry config change (apply-node with a
  mirror change) and DELETES directories it does not own: Spegel's per-registry dirs and `_backup`. Restart the
  node's Spegel pod right after such an apply. On a fresh boot Spegel starts later, so no action needed.
- Never set `skipFallback: true` on Talos mirrors while Spegel prepends (1.1): pulls silently bypass zot.
- keep secrets out of config files: init container pattern (`ncps-secret`, `zot-secrets`, `talos-factory-secrets`).
- Arcane never redeploys its own stack: bump it with `just docker arcane-up` (1.5). A NAS stack deploy fails while
  OpenBao is down or sealed (hook login), running stacks are not affected.
- LB IPs (`192.168.42.0/26` pool) are BGP-only (Cilium -> UniFi), nothing answers ARP. Hosts INSIDE
  `192.168.42.0/24` (NAS `bond1` .10, nutpi, nodes) treat them as on-link -> ARP fails -> "no route to host" after
  ~3s. Fix: /32 routes via a gateway on ANOTHER VLAN (NAS: via 192.168.2.1) or node next hops (nutpi, ups-cascade).
  Via the same-VLAN gateway hairpins and UniFi drops it. Static node next hops are safe for `Cluster` services
  (envoy-internal/external `.30`/`.31`, frps `.36`, gaming `.37`, mitmproxy `.69`) and kube-api `.20` (`Local`, but
  apiserver on every node); not for `Local` jellyfin `.35` and blocky `.53` (2026-12-13). The NAS boot routes
  (1.4, `BGP_ROUTE_IPS`) cover the LB IPs the NAS must reach: add new ones there when needed.

## 8. Decisions log

- D1: single zot-cache instance, path-prefixed upstreams, Talos `overridePath` (user choice).
- D2: talos-factory core artifacts stay direct ghcr.io; reason: zot tags/list local-only breaks factory version
  discovery. Revisit only with periodic sync of `siderolabs/imager` (heavy).
- D3: zot-registry pushes via API key; cache stays anonymous.
- D4: talos-factory does NOT push into zot-cache (retention would delete schematics; anon-writable).
- D5 (2026-12-13, SUPERSEDED 2026-12-15 by D8): no DR prep before the user's own full DR from scratch. The
  findings from that run decide the DR work. Until then, don't do DR tasks, the T4a chart registry prefix, the
  leelee data-restore drill (local S3 + kopiur/CNPG restore), or a `just talos init <cluster>` recipe. Bootstrap
  work stays pure refactor.
- D6 (2026-12-14): no periodic zot warm job (T7 one-off only). Different chart image versions are fine.
- D7 (2026-12-14): Talos mirrors without `skipFallback` (Spegel prepend needs `[host]` tables; with the Internet
  up a zot problem falls back to upstream instead of failing).
- D8 (2026-12-15): DR work is back on, planned for two scenarios at once (section 0: A no internet + pools
  survive, B fire + internet); one task at a time, each after the user says go. The user's own full DR from
  scratch (old D5) becomes a drill of this plan.
- D9 (2026-12-15): bootstrap machine = liadtop; rebuilt from nixlab (GitHub mirror) if it is lost too.
- D10 (2026-12-15): KeePassXC is always available (clouds + pendrives). An off-site disk with the kit (T20),
  refreshed quarterly.
- D11 (2026-12-15): the kit lives on tank for A; what is needed before the NAS is up (ISOs: TrueNAS, NixOS,
  Raspberry Pi OS; config backups) is also on liadtop and the off-site disk.
- D12 (2026-12-15, done): Arcane from compose; every NAS stack env value in OpenBao (plain values too), fetched by
  the pre-deploy hook; first tier (zot, openbao, arcane) keeps a local copy.
- D13 (2026-12-15): Flux + Arcane offline source = git mirror on the NAS (T18), Flux kind stays GitRepository.
  GitHub stays the everyday source.
- D14 (2026-12-15): B restores DBs from pg_dump by hand (CNPG barman bucket is not in borg). tank is restored last;
  anything needed earlier belongs on fast (even as a copy).
- D15 (2026-12-15): new hardware = per-device checklist (T21), no hardware-agnostic config.
- D16 (2026-12-15): Arcane comes back offline (S4); the hook's chicken-and-egg with OpenBao is accepted: first
  tier starts by hand, deploys need OpenBao, restarts don't.

## 9. Dropped ideas

- DROPPED: persistent volume for Flux source-controller (only helps a running cluster, not rebuild).
- DROPPED: talos-factory pulling via zot-cache (D2).

# DR-PLAN: air-gapped disaster recovery (agent notes)

Audience: Claude only. Terse by design. Verify every "FACT" again before acting (written 2026-10-10, updated
2026-10-11 after the towonel -> tailscale migration, 2026-12-13 after the bootstrap rewrite; may be stale).

## 0. Goal / scope

- GOAL: rebuild whole homelab (NAS + k8s cluster `deedee`) from scratch with zero or minimal internet.
- ASSUME: all backups survive: borg (`/mnt/fast/docker`, `/mnt/fast/backups`, tank), kopiur PVC backups, garage data
  (`DATA_S3_DIR`), zot dirs (`${DATA_DOCKER_DIR}/zot/*`), openbao data.
- NON-GOAL: keeping a running cluster alive during an internet outage (different problem; see 9.DROPPED).
- STATUS: nothing below implemented yet. On hold until the user's full DR from scratch (D5). Ask user before
  starting any task.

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
  `/cache`). on-demand sync, 7 upstreams,
  `content: prefix "**" destination /<host>`. `http.compat: [docker2s2]` required. No `sync.downloadDir`
  (only needed with remote storage; staging lives in the repo dirs).
- cache retention (current): keepTags `mostRecentlyPulledCount: 1`; keepUntagged `mostRecentlyPulledCount: 1` +
  `pulledWithin: 168h`; retention delay 24h; gcInterval 24h, gcDelay 1h.
- Both zot instances use local storage now: dedupe = hardlinks, `cache.db` is rebuildable. `meta.db` (registry)
  holds users' API keys (CI, talos-factory push): on loss re-create them in the UI and update the CI and
  talos-factory secrets.
- `${DATA_DOCKER_DIR}/zot/secret` is backed up; `/mnt/fast/registry` is not (rebuild images from their recipes).
- Talos mirrors (`talos/deedee/cluster.yaml` `registryMirrors`, rendered by `talos/machineconfig.yaml.j2`):
  7x `RegistryMirrorConfig` `url: http://nas-k8s.internal:5010/v2/<host>`, `overridePath: true`, `skipFallback: true`.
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
- KNOWN ISSUE K1 (observed 2026-10-10 15:00Z): COLD PULL TIMEOUT. On-demand sync is synchronous: zot answers the child
  manifest GET only after the full image is downloaded to `downloadDir` AND pushed to S3. Large images exceed
  containerd "timeout awaiting response headers" -> `ErrImagePull` (DeadlineExceeded).
  - example: `ghcr.io/bjw-s-labs/forgejo-runner:ubuntu-24.04@sha256:8b7a25c7...` (amd64 child `sha256:4978da80...`):
    download 15:00:29->15:00:52, S3 push ->15:02:11 (~1m40s); node pulls failed 15:00:59 / 15:01:01; forgejo runner
    task pods deleted by runner (jobs failed).
  - self-heals: sync completes in background, next pull served from cache. `skipFallback: true` => no upstream
    fallback. Small images stay under timeout.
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

### 1.3 Inventory (snapshot 2026-12-13; regenerate before implementing)

- running cluster images: 170 distinct. by registry: ghcr.io 90, docker.io 24 (explicit + implicit), quay.io 23,
  registry.k8s.io 17, registry.ajgon.casa 9, mirror.gcr.io 3, gsoci.azurecr.io 1, + UNMIRRORED below.
- UNMIRRORED cluster registries (pull direct -> fail offline; `skipFallback` irrelevant, no mirror at all):

| registry | used by |
| --- | --- |
| code.forgejo.org | forgejo-system/forgejo |
| data.forgejo.org | forgejo-system/runner |
| registry.erwanleboucher.dev | forgejo-system/runner (runner-k8s-plugin) |

- repos with >1 version running simultaneously: `registry.k8s.io/sig-storage/csi-node-driver-registrar`,
  `quay.io/prometheus-operator/prometheus-config-reloader`, `mirror.gcr.io/coredns/coredns` (kube-system 1.14.7 +
  mitmproxy sidecar 1.15.0) -> current retention (keep 1) will evict one of each after 7d unless re-pulled.
- Flux: 107 HelmReleases, ALL via `OCIRepository` (107 objects; 215 files match `kind: OCIRepository`). URLs by
  host: ghcr.io 101, quay.io 3, code.forgejo.org 1, gsoci.azurecr.io 1, mirror.gcr.io 1.
  No HelmRepository, no Bucket. Flux source-controller pulls directly (containerd mirrors DO NOT apply).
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
  `kubernetes/apps/network/envoy-gateway/certificate.yaml` (+ clusterissuer file).
- Talos boot: matchbox profile -> `docker/matchbox/config/assets/talos-nuc-12.ipxe` L39
  `kernel https://talos.ajgon.casa/pxe/<schematic>/v1.14.8/metal-amd64-secureboot` (FACTORY DEPENDENCY).
  installer: `talos/machineconfig.yaml.j2` `installer.image`
  `talos.ajgon.casa/installer-secureboot/<schematic>:v1.14.8` (FACTORY DEPENDENCY).
  schematic `3158c22eb3c614983204dc3033adff59b8e0de7cafc71c9d7aca10f69f84e43c`. alpine debug entry uses
  dl-cdn.alpinelinux.org (ignore, debug only).
- zot-registry already holds `talos/images/installer-secureboot/<schematic>:<ver>`, `talos/images/metal-installer/...`,
  `talos/cache`, `talos/schematic` (synced from old registry).
- talos-factory (`ghcr.io/siderolabs/image-factory:v1.9.0`): discovers Talos versions by LISTING TAGS of
  `siderolabs/imager` (`internal/artifacts/versions.go:35`, read in v1.7.2). Unknown: does it serve cached
  PXE/installer offline when version listing fails? -> must test (task T6).
- tuppr (`kubernetes/apps/system-upgrade/tuppr/upgrades/talosupgrade.yaml`) sets only `spec.talos.version`
  (renovate `custom.talos-factory`); the installer ref it upgrades to comes from the factory (check how, T6).
- NAS compose images (non-zot, non-garage): ghcr.io (borgmatic, ncps, openbao, image-factory, socket-proxy,
  traefik-to-unifi, tailscale, hf-mirror), docker.io implicit (alpine, docker, python, garage-ui),
  quay.io (matchbox, node-exporter, smartctl-exporter), public.ecr.aws (traefik), registry.gitlab.com (tftpd),
  registry.${ROOT_DOMAIN} (cameras).
- NAS docker daemon: `Mirrors: null`, insecure CIDRs `127.0.0.0/8`, `::1/128` => `localhost:5010` works over http
  with NO daemon change. Only docker.io supports daemon `registry-mirrors`.
- VPS (mandark) stacks: `traefik-vps`, `rustdesk`, both deployed by ansible (`docker_compose_stacks`).
  Everything else under `docker/` runs on the NAS.
- Renovate: `.renovate/homeOpsBase.json5` has `registryAliases: {"mirror.gcr.io": "docker.io"}` and customManager
  regex `oci://(?<depName>[^:]+):(?<currentValue>\S+)`. flux/kubernetes managers scan `*.yaml(.j2)`.
- borgmatic (`docker/borgmatic/config/homelab.yaml`): sources `/mnt/fast/backups`, `/mnt/fast/docker`;
  `exclude_if_present: .nobackup`; repos on BorgBase (EU+US) = INTERNET to restore.

### 1.4 Remote access + public ingress (tailnet, since 2026-10-11)

- NOT part of the air-gapped bootstrap (needs internet by definition); restore after S11. Towonel/WireGuard are gone.
- Tailscale SaaS, managed in `opentofu/tailscale.tf` (policy, DNS, settings, node keys). OAuth client tag
  `tag:provisioner` owns `tag:router` + `tag:edge` (client can mint keys only for its exact tag set or owned tags).
- Login: Pocket-ID OIDC (`id.${ROOT_DOMAIN}`, public backend-only route) + break-glass passkey.
- Tailnet Lock ON, signing nodes liadtop + work, NOT manageable by tofu/API. New nodes need a key pre-signed on a
  signing node: `tofu output -raw tailscale_<node>_auth_key | xargs tailscale lock sign`. Disablement secrets
  offline (KeePassXC + offline copy).
- NAS: `docker/tailscale` (host network) = subnet router `192.168.42.0/24`, `192.168.2.0/24` + exit node,
  `tag:router`. State `/mnt/fast/docker/tailscale` IS in borg -> restored NAS keeps its identity, no new key needed.
- NAS host routes (TrueNAS boot script, NOT in git): `ip route replace 192.168.42.{20,30,31,35,53,69}/32 via
  192.168.2.1` (2026-12-13; `.36` frps and `.37` gaming left out on purpose).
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

## 2. Target DR bootstrap chain

```text
S1 NAS OS install (TrueNAS media)                         [internet or local ISO]
S2 restore borg -> /mnt/fast/docker (openbao, garage meta...), garage data; rebuild registry images
S3 docker load bootstrap images (garage, zot, alpine)     [T1]
S4 start zot (registry+cache, no garage dependency)      [no internet]
S5 start remaining NAS stacks via localhost:5010          [T2]
S6 openbao unseal, traefik-nas, matchbox, talos-factory
S7 PXE boot nodes: kernel from matchbox static assets     [T6]
S8 talos apply; installer from registry.ajgon.casa        [T6]; core images via mirrors [T3]
S9 bootstrap helmfile charts via zot-cache                [T4a]
S10 flux-instance: manifests artifact via zot-cache       [T4c]; sync source = local OCI artifact [T5]
S11 flux apps: charts via zot-cache [T4b], images via mirrors [T3], kopiur restores PVCs (mover images cached [T7])
```

## 3. Tasks

Format: ID | priority | deps | what | how | acceptance | risks.

### T1 bootstrap image archives (MUST)

- deps: none.
- what: offline copies of images that cannot come from zot-cache: zot, garage (+ alpine used by `*-secrets` inits;
  consider docker-socket-proxy/arcane if needed to deploy stacks).
- how: scheduled job / borgmatic `before_backup` hook on NAS: `docker save <img@digest> | zstd > /mnt/fast/backups/
  bootstrap-images/<name>.tar.zst`; keep only current digests (read from `docker/zot/compose.yaml`,
  `docker/garage/compose.yaml`). Runbook: `docker load`. Or: put archives next to repo clone.
- accept: archives exist, refreshed after image bumps, restore tested with `docker load` on a clean host.
- risks: docker socket access needed (socket-proxy is read-only for me; job must run on NAS with rw socket).

### T2 NAS compose images through zot-cache (MUST)

- deps: T1 (zot/garage excluded), add upstream `registry.gitlab.com` (+ `public.ecr.aws`, `codeberg.org` exists) to
  `docker/zot/config/cache.yaml`.
- what: rewrite `image:` in NAS stacks to `localhost:5010/<host>/<repo>...`; implicit docker.io ->
  `localhost:5010/docker.io/library/<x>` or `.../docker.io/<ns>/<x>`.
- exclude: `docker/zot`, `docker/garage`, VPS stacks (`traefik-vps`, `rustdesk`; mandark has no
  zot), images from `registry.${ROOT_DOMAIN}` (local).
- renovate: add `registryAliases` `"localhost:5010/ghcr.io": "ghcr.io"` etc. per host. VERIFY docker-compose manager
  honours registryAliases with path prefix (renovate docs) before mass rewrite; test with `renovate --dry-run` or
  local config validator if possible.
- accept: `docker compose pull` on NAS hits zot-cache (zot-cache logs show sync), renovate still proposes updates.
- risks: if zot-cache down, NAS stack updates fail (accepted). Arcane deploy flow unknown (manager location?).

### T3 mirrors for unmirrored cluster registries (MUST)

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

### T6 Talos boot without talos-factory (MUST)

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

### T7 cache warming CronJob (MUST; raised from SHOULD due to K1)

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

### T8 relax cache retention (SHOULD)

- `docker/zot/config/cache.yaml`: keepTags `mostRecentlyPulledCount: 3` + `pulledWithin: 720h`;
  keepUntagged same. Rationale: NAS+cluster share repos at different versions; multi-version repos (1.3).
- user originally chose "keep 1 most recent tag" -> CONFIRM change with user.

### T9 offline drill (SHOULD)

- run zot-cache with upstreams unreachable (e.g. temporary compose override with bogus DNS / network without egress)
  and test: tag pull falls back to local, digest pull served, timing acceptable. Measure bootstrap-scale latency.
- test cluster `leelee` (3 QEMU Talos VMs on the claude box, `kubernetes/clusters/leelee`, `talos/leelee`) is the
  rehearsal ground: Flux was all-Ready ~14 min after a full `just bootstrap cluster` from wiped VMs (2026-12-12). NAS is
  firewalled out there, so a drill only needs the zot-cache reachable instead.
- consider `manifestCheckInterval` only if timings bad (note: in-memory, resets on restart).

### T10 TLS without internet (COULD)

- `letsencrypt-production` cannot issue offline. Options: back up envoy-gateway certificate secret (kopiur/borg?),
  or temporary switch to `openbao` issuer during DR. Document in runbook.

### T11 runbook (MUST, last)

- write `DR-RUNBOOK.md` (human readable) from section 2 + task outputs: exact commands, order, secrets needed
  (openbao unseal key, VAULT_TOKEN, zot API key, arcane envs), verification per step.

## 4. Priority order

T7 -> T1 -> T2 -> T3 -> T6 -> T4 -> T5 -> T8 -> T9 -> T10 -> T11.
(T7 first: K1 hurts the running cluster today, not only DR.)

## 5. Unavoidable internet (document, do not solve unless asked)

- BorgBase restore (unless user keeps local/offline borg copy) -> suggest local repo copy.
- TrueNAS install media.
- LE certs (T10 mitigates).
- new talos-factory builds (8.D2).
- app runtime downloads; nix paths not in ncps.
- Tailscale control plane + DigitalOcean VPS: remote access and public ingress (1.4). Not needed for the LAN
  bootstrap itself.

## 6. Open questions (ask user)

- Q1: ANSWERED - see VPS stacks in section 1.
- Q2: PARTLY ANSWERED: Arcane manager = TrueNAS app `ix-arcane` on the NAS, deploys stacks by GitOps sync of
  `docker/<stack>/compose.yaml` from git (logs: `GitOps sync completed ... composePath=docker/...`); NAS only -
  mandark is ansible-managed. STILL OPEN: which git remote it syncs from -> offline deploy path.
- Q3: OK to relax cache retention (T8)?
- Q4: T5 option A (runbook) or B (CI artifact)?
- Q5: local offline copy of borg repos acceptable/possible?

## 7. Gotchas from zot rollout (avoid repeating)

- bind-mount dirs auto-created by docker are root-owned; zot runs 1000:1000 -> pre-create + chown (sync downloadDir
  failed silently with permission denied while container reported healthy).
- zot config extension decides parser (YAML must be `.yaml`).
- `docker compose` not available in sandbox; validate compose with `yq 'explode(.)'`; validate zot config with
  extracted binary `zot verify` (crane export image, path `usr/local/bin/zot-linux-amd64`).
- sandbox cannot reach `*.ajgon.casa` over HTTPS; docker access = logs/inspect only (read-only socket proxy).
- markdown/yaml line limit 120 (`.markdownlint.yaml`, `.yamllint`).
- keep secrets out of config files: init container pattern (`ncps-secret`, `zot-secrets`, `talos-factory-secrets`).
- LB IPs (`192.168.42.0/26` pool) are BGP-only (Cilium -> UniFi), nothing answers ARP. Hosts INSIDE
  `192.168.42.0/24` (NAS `bond1` .10, nutpi, nodes) treat them as on-link -> ARP fails -> "no route to host" after
  ~3s. Fix: /32 routes via a gateway on ANOTHER VLAN (NAS: via 192.168.2.1) or node next hops (nutpi, ups-cascade).
  Via the same-VLAN gateway hairpins and UniFi drops it. Static node next hops are safe for `Cluster` services
  (envoy-internal/external `.30`/`.31`, frps `.36`, gaming `.37`, mitmproxy `.69`) and kube-api `.20` (`Local`, but
  apiserver on every node); not for `Local` jellyfin `.35` and blocky `.53` (2026-12-13). The NAS boot routes
  (1.4, not in git) cover the LB IPs the NAS must reach: add new ones there when needed.

## 8. Decisions log

- D1: single zot-cache instance, path-prefixed upstreams, Talos `overridePath` (user choice).
- D2: talos-factory core artifacts stay direct ghcr.io; reason: zot tags/list local-only breaks factory version
  discovery. Revisit only with periodic sync of `siderolabs/imager` (heavy).
- D3: zot-registry pushes via API key; cache stays anonymous.
- D4: talos-factory does NOT push into zot-cache (retention would delete schematics; anon-writable).
- D5 (2026-12-13): no DR prep before the user's own full DR from scratch. The findings from that run decide the
  DR work. Until then, don't do DR tasks, the T4a chart registry prefix, the leelee data-restore drill
  (local S3 + kopiur/CNPG restore), or a `just talos init <cluster>` recipe. Bootstrap work stays pure refactor.

## 9. Dropped ideas

- DROPPED: persistent volume for Flux source-controller (only helps a running cluster, not rebuild).
- DROPPED: talos-factory pulling via zot-cache (D2).

# `ups_cascade`

Ordered shutdown of the homelab when the UPS goes on battery, driven from the NUT
primary (`nutpi`). Companion to the `nut` role, which owns the NUT server config
itself. Designed 2026-08-07; this file is the reasoning, `files/ups_cascade.py` is
the implementation.

## The hardware constraint everything follows from

PowerWalker VI 750 R1U, four outlets:

| Outlet | Load |
| --- | --- |
| 1 | UniFi switch (PoE for the whole network stack), NAS (TrueNAS) |
| 2 | `blossom` / `bubbles` / `buttercup` (Talos), Proxmox VE (`proxmox`) |
| 3 | `nutpi` (NUT primary) |
| 4 | ISP router (no configuration possible) |

**The outlets are not individually switchable.** The driver exposes no `outlet.*`
variables and `LIST CMD` has only global `load.off` / `load.on` /
`shutdown.return`. Electrically it is one bank; the four sockets are physical
convenience only. Sequencing therefore has to happen in software timing, and any
power cut is all-or-nothing.

Ordering is forced by two dependencies:

- Talos mounts **28 NFS shares from `nas-k8s.internal`**. If the NAS goes first those
  mounts hang and the drain stalls. NAS must follow Talos.
- PVE backs up to PBS, a VM on the NAS, and its guests may use NAS storage. PVE
  must be down before the NAS.
- The switch carries all NUT traffic and the Pi coordinates everything, so the Pi
  cuts the bank last, killing itself, the switch and the router together.

## Budget

Load is ~55% of 450W with everything up, and the battery then loses **~9.6%/min**
(measured 2026-12-31, below). What each case leaves:

| Case | Point of no return | Nodes down | Handoff |
| --- | --- | --- | --- |
| Measured, drain 44s | 2:18, 78% | 4:15, 64% | 4:32, 63% |
| Estimate, drain hits its 180s cap | 4:34, ~56% | 6:31, ~42% | 6:48, ~41% |
| Estimate, Talos and nodes-down at their deadlines | 6:00, ~42% | 8:00, ~25% | 8:15, ~24% |

The Talos deadline went from 420s to 300s on 2027-01-01, and the mount timeout from 120s to
60s: at this load the old ones left ~6% once the nodes were off, below LB at 15%
(`nut_battery_charge_low`), where `upsmon` shuts down on its own. 300s covers preflight and
cordon (19s + 8s measured, cordon 15s in August), the drain cap (180s) and the mount timeout
(60s, measured 5s).

**What still does not fit**: a second nodes-down window (the retry, +120s), or PVE or the NAS
running into their own 300s deadlines as well. More load or an older battery eats into the
rest, so re-measure when either changes.

### Measured, 2026-12-31

First full run with PVE and with the Pi on Debian, load 56% at the start. Nothing hit a
deadline.

| Event | Since `mains_lost` | Charge |
| --- | --- | --- |
| `talos_begin` | 1:02 | 91% |
| `talos_cordoned` | 1:29 | 86% |
| `talos_drained` (44s) | 2:13 | 79% |
| `talos_point_of_no_return`, `pve_begin` | 2:18 | 78% |
| `pve_down` (13s) | 2:31 | 76% |
| `talos_nodes_down` | 4:15 | 64% |
| `nas_down` | 4:27 | 63% |
| `handoff` | 4:32 | 63% |
| FSD at 20% | 21:09 | 20% |
| `pi_shutdown`, then the bank is cut | 21:16 | 19% |

- Discharge: ~9.6%/min up to the point of no return (46-60% load), ~8.5%/min averaged
  up to `talos_nodes_down`, ~2%/min after handoff (15-17% load).
- **The end is a cliff**: 28% to 20% in the last minute, at unchanged load. Don't lower
  `ups_cascade_fsd_charge`.
- `nas_down` means port 22 closed, not powered off: the load dropped only 25s later and
  settled after ~2 min. Harmless, handoff leaves far more time than that.
- Recovery: Pi booted 19:47:40, nodes `Ready` 19:52:33, uncordoned by 19:52:41. The NAS
  stayed off, see item 4 of "Verify after first apply".

### Measured, 2026-08-09

Three real discharges agree: **~6.3%/min at full load**, so ~16 minutes total. Load
read 40–42% with everything up and dropped to 27–28% once the NAS was down, i.e. the
NAS alone is ~67W. Phase timings from the first full run:

| Phase | Elapsed | Charge spent |
| --- | --- | --- |
| ride-through | 60s | 6% |
| cordon | 15s | 3% |
| drain | 188s — **hit the 180s cap** | 19% |
| mount gate | <1s | 0% |
| shutdown stagger (3 × 15s) | 46s | 5% |

The drain is by far the most expensive phase. It was briefly raised 180 → 240 on
the assumption it needed longer; a second run disproved that and it is back at
180. The drain is **bimodal**: 139 of 142 pods terminate in ~50s and the same
three never do (`flux-system/helm-controller`, `system-upgrade/tuppr` ×2), so the
timeout is only ever spent waiting for pods that were never going to finish.
Lowering it further is tempting but not yet justified — the bulk phase took ~50s
in one run and closer to ~170s in another, and the cause of that spread is
unknown.

Triggering on time-on-battery rather than a charge threshold is deliberate. A
10-minute UPS is not a ride-through device. Waiting for, say, 50% charge would
consume half the runway before the cascade even starts, and the cascade needs
most of it.

## State machine

```text
IDLE (OL)
  │ ups.status → OB
  ▼
RIDE_THROUGH ──────────── mains_lost
  ├─ OL returns <60s ──── mains_restored (blip) ──→ IDLE
  ├─ within abort cooldown → ride_through_skipped, straight to TALOS,
  │                          abort disabled for this run
  └─ 60s elapsed ──────── ride_through_expired
       ▼
TALOS   talos-shutdown.sh --ups   (UPS_DEADLINE 300s, daemon backstop +60s)
  │       talos_begin → talos_preflight_ok → talos_cordoned → talos_drained
  │                   → talos_mounts_clear
  ├─ OL stable 30s, BEFORE point of no return
  │     └─→ cascade_aborted: SIGTERM the process group, kubectl uncordon ×3,
  │         arm a 15-minute cooldown ──→ IDLE
  └─ talos_point_of_no_return
        ▼
     ═══ COMMITTED — no abort from here ═══
        ▼
        │  also: PVE shutdown via its API (in parallel, see "Proxmox VE")
NODES_DOWN   poll TCP 50000 on .21/.22/.23 until all refuse, or 120s
        │  still answering at the deadline → retry talosctl shutdown from here,
        │  where the per-node exit status is logged, then wait one more window
        ▼   talos_nodes_down | talos_nodes_down_timeout → talos_nodes_down_giving_up
NAS     wait for PVE down (TCP 8006 gone) or ups_cascade_pve_deadline, then
        wait for TCP 22 to answer, then
        ssh truenas_admin@nas-k8s.internal 'midclt call -j system.shutdown <reason>'
        │    poll TCP 22 until it stops answering, or 300s
        ▼                          nas_begin → nas_down | nas_timeout
                                   nas_begin → nas_unreachable → nas_timeout
HANDOFF                            handoff
        │  The daemon stops here permanently and only samples telemetry.
        │  ~55W left: switch, APs and ISP router stay up for another 10+ min.
        ▼
  orchestrator: battery.charge <= 20 → `upsmon -c fsd`
        └─→ SHUTDOWNCMD = /usr/local/sbin/ups-cascade-shutdown
                 logs pi_shutdown, sync, /sbin/shutdown -h +0
              → POWERDOWNFLAG → upsdrvctl shutdown
              → bank cut after ups.delay.shutdown (20s)

  mains returns → shutdown.return re-powers the bank (ups.delay.start 30s)
       → Pi boots → ups-cascade-recover.service
```

### Why the Pi's own shutdown is left to stock `upsmon`

The orchestrator deliberately does nothing in `HANDOFF`. If it also owned the
final trigger there would be two decision-makers, and the failure mode is
severe: `upsmon` hitting LB mid-drain would FSD, shut the Pi down and kill the
bank **with Ceph mounts live** — precisely the wedge the whole design exists to
avoid.

The orchestrator does own **when**, though, and that is a correction to the
original design. It first left the trigger entirely to `upsmon`'s LB. That does
not work on this hardware, established over two runs on 2026-08-09:

- `LB` is set only from the device's own HID status bits —
  `usbhid-ups.c:1922` sets it from `LOWBATT | TIMELIMITEXP | SHUTDOWNIMM` and
  never compares `battery.charge.low` or `battery.runtime.low`.
- This UPS trips it at `runtime <= 300`, and `battery.runtime` was measured as
  quantised to 60-second steps and **non-monotonic**, oscillating 240/300/360/420
  while charge fell smoothly. During a real cascade the `LB` flag appeared for a
  single 5-second sample and cleared again.
- The thresholds cannot be moved. `override.battery.*` in `ups.conf` changes only
  the reported value, and `main.c:298-302` marks overridden variables
  `ST_FLAG_IMMUTABLE`, which strips `ST_FLAG_RW` and *blocks* the write that might
  have worked. With the overrides removed, `upsrw -s battery.charge.low=95` and
  `battery.runtime.low=1000` both return `OK` and then revert — this firmware
  rejects both.

So the final trigger is gated on `battery.charge`, which is monotonic and well
behaved, at `ups_cascade_fsd_charge` (default 20). `upsmon` still performs every
part of the shutdown — FSD, `POWERDOWNFLAG`, `SHUTDOWNCMD`, killpower — we only
choose the moment.

The device's own LB was first left in place as the backstop for a dead
orchestrator. That was wrong, and became visible in December 2026: with the load
at ~50% and an ageing battery, `battery.runtime` read 480–660 at full charge, so
`runtime <= 300` was a few minutes into an outage, mid-drain. OB+LB is critical
for `upsmon`, which would have shut the Pi down and cut the bank with Ceph mounts
live, and the NAS, a NUT secondary that shuts down on LB, would have gone with
NFS still mounted. The `nut` role now runs the driver with `ignorelb`, which drops
the device's LB and raises LB from `battery.charge < battery.charge.low`
(`nut_battery_charge_low`, default 15) instead. The firmware rejects writes to the
threshold, but with `ignorelb` the driver compares against the `override.` value
in `ups.conf` itself (`drivers/dstate.c` `status_commit()`), so the override is
the mechanism rather than a cosmetic change of the reported value.
`ups_cascade_fsd_charge` must stay above it, which the role asserts: in a healthy
run FSD is declared at 20% after `handoff` and LB never matters.

This does not reintroduce the two-decision-makers problem described above,
because the trigger arms strictly after `handoff`: by then Talos and the NAS are
already down, so it cannot fire mid-drain.

### Why abort stops at the point of no return

With a 60s trigger, a 61-second blip starts a cascade, so mid-cascade mains
return is the common case rather than an edge case. Before the first
`talosctl shutdown` the only damage is a cordon and a drain: recovery is
`kubectl uncordon` and pods reschedule. After it, a half-powered-off cluster is
the wedge state, so the run must complete.

The 15-minute cooldown exists because a flapping grid would otherwise drain the
cluster repeatedly. A re-trigger inside the cooldown skips the ride-through and
disallows aborting — by then there is not enough battery left to keep gambling on
the power coming back.

## Proxmox VE

The PVE host (`ups_cascade_pve_host`, MS-01) is shut down **at the point of no
return**, not after the ride-through. Nothing powers it back on but the power
button or AC loss, so a blip the cascade aborts must never reach it. From there it
runs in parallel with the Talos nodes powering off: `POST
/nodes/<node>/status command=shutdown`, which makes PVE stop its guests
(`pve-guests`, the agent's VM among them) and power off. The NAS phase waits for it,
because PBS, where PVE backs up to, is a VM on the NAS. It counts as down once
TCP 8006 stops answering after the API accepted the shutdown; like the NAS, an
unreachable PVE is not a PVE that is down. A refused or unreachable call is
retried every 15 s. `ups_cascade_pve_deadline` (300 s) counts from the point of no
return; past it the NAS goes anyway (`pve_timeout`). The NAS deadline starts only
after that wait. Events: `pve_begin`, `pve_shutdown_issued` |
`pve_shutdown_failed` | `pve_unreachable`, then `pve_down` | `pve_timeout`.

On 2026-12-31 PVE was down 13 s after the call, long before the nodes, so it cost no
extra time. In the worst case the wait adds up
to `ups_cascade_pve_deadline` minus the nodes' power-off time before the NAS
phase, at the lower post-Talos load.

Credentials: the API is called with a token, user `ups-cascade@pve`, token
`cascade` (privilege-separated), both holding role `UPSCascade` (`Sys.PowerMgmt`,
plus `Sys.Audit` for the check) on `/nodes/<node>` only: it can power the node
off and read its status, nothing else. The role makes it on PVE by delegation and
writes the secret to `/var/lib/ups-cascade/pve-token` (root, 0600). PVE shows a
secret only once and cannot regenerate one, so a new secret means a new token: it
is made when the token or the file is missing, or with
`-e ups_cascade_pve_rotate_token=true`. The Pi dials `ups_cascade_pve_addr` and
verifies the certificate against `ups_cascade_pve_name` with the homelab root
(pinned to `/var/lib/ups-cascade/pve-ca.pem`), so no DNS is involved: Blocky runs
on the cluster being drained. The hourly check adds `pve_api` and
`pve_permission` (`Sys.PowerMgmt` on the node, as the token sees it).

## Event log

`/var/lib/ups-cascade/events.jsonl`, JSON Lines, one object per line, `fsync`ed
on every write and mirrored to the journal. Two record types:

```json
{"ts":"2026-08-07T21:14:03Z","type":"event","event":"mains_lost","phase":"ride_through","status":"OB DISCHRG","charge":100,"runtime":840,"load":42}
{"ts":"2026-08-07T21:14:08Z","type":"sample","phase":"ride_through","status":"OB DISCHRG","charge":98,"runtime":812,"load":42}
```

`sample` records are emitted every `poll_interval` whenever the phase is not
`IDLE`, so a full 20-minute discharge is about 250 lines. That is deliberate:
**the log doubles as the calibration dataset**, and after the first real outage
the discharge curve is available without staging a test.

```sh
jq -r 'select(.type=="event") | [.ts, .event, .charge, .runtime] | @tsv' events.jsonl
jq -r 'select(.type=="sample") | [.ts, .charge, .runtime, .load] | @csv' events.jsonl
```

Rotation is size-based with 24 generations kept — this is outage history worth
keeping for years, at a few KB per event.

### The journal is kept across reboots

The Pi used to run Raspberry Pi OS, which ships `Storage=volatile` and loses the
journal on every reboot, including the Pi's own shutdown at the end of a cascade. The role overrides it with
`/etc/systemd/journald.conf.d/50-ups-cascade.conf` (`Storage=persistent`, capped at
`ups_cascade_journal_max_use`). SD card wear is negligible: an idle Pi writes a few
entries an hour, and journald's sync interval would not batch them anyway, because the
kernel writes dirty pages back after about 30 s. A RAM log copied out periodically
(log2ram) would only lose the logs of a crash.

## An unreachable NAS is not a NAS that is down

The NAS counts as down when TCP 22 stops answering, and a host that cannot be
reached at all does not answer either. On 2026-09-19 the cascade still pointed at
`nas.internal`, a VLAN the Pi cannot reach: ssh timed out, the port read as
closed, and the log said `nas_down` while the NAS kept running. The NAS is now
shut down only once port 22 has answered; until then the phase waits for it, logs
`nas_unreachable` once, and gives up with `nas_timeout reason=unreachable` at
`ups_cascade_nas_deadline`. `nas_down` is only logged for a NAS that answered and
then went away.

## Boot recovery

`ups-cascade-recover.service` runs once at boot. It is gated on a marker in
`state.json` set at the point of no return and cleared only after a successful
uncordon, so it never touches nodes that were cordoned by hand for unrelated
maintenance.

**Nodes `Ready` is the only precondition.** It waits for that, uncordons, clears
the marker, and only then polls Ceph health for the log.

An earlier version gated the uncordon on Ceph being healthy first, to avoid
releasing ~183 pods onto storage that was not yet serving. That gate was
unsatisfiable and deadlocked on 2026-08-09. Two reasons, either sufficient:

- It read health by `kubectl exec` into `rook-ceph-tools`, which does not carry
  the `rook_cluster` label, so the drain deletes it — and it cannot be rescheduled
  while the nodes are cordoned.
- After a real power cycle every Ceph mon and OSD is gone too. They are
  Deployments, so their pods need scheduling, and **nothing schedules on a
  cordoned node**. Ceph cannot become healthy before the uncordon that the gate
  was blocking.

The original manual procedure was right: uncordon is the only required step. The
cold-start CrashLoop wave is noisy but self-healing, and it is unavoidable — the
storage is itself made of pods. Ceph health is now reported after the fact via the
`CephCluster` CR (no `exec`, no toolbox), purely so the log shows how long the
cold start took. `recover_ceph_timeout` is informational and does not fail the
unit.

### Without a reboot of the Pi

If mains returns after `handoff` but before the bank is cut, the servers are
already off and the Pi never reboots, so the boot unit never runs and the marker
stays set. That happened after the 2026-09-19 outage and the marker sat there for
40 days. The daemon therefore also checks, every 5 minutes while `IDLE`, whether
the marker is set (re-read from `state.json`, so it sees the boot unit's work).
If it is, it waits for all nodes `Ready` exactly like the boot unit, uncordons and
clears the marker, logging the same `recover_*` events with `source=monitor`. The
servers still have to be powered on by hand in that case: nothing cut their power,
so "power on after AC loss" never fires.

## Fixed paths

These are constants, hardcoded in `tasks/main.yaml` and in `ups_cascade.py`
rather than templated. Nothing chooses between them, so parameterising them only
made two places to keep in sync:

| Path | Contents |
| --- | --- |
| `/var/lib/ups-cascade/` | `events.jsonl`, `state.json`, `kubeconfig`, `talosconfig`, `.ssh/` |
| `/usr/local/lib/ups-cascade/` | `ups_cascade.py`, `talos-shutdown.sh` |
| `/etc/ups-cascade/ups-cascade.env` | systemd `EnvironmentFile` |
| `/usr/local/sbin/ups-cascade-shutdown` | `upsmon` `SHUTDOWNCMD` wrapper |

The Ceph namespace (`rook-ceph`) is fixed for the same reason.

`/var/lib/ups-cascade` and `/etc/ups-cascade` are `root:debug` `0750`, and
`events.jsonl`, `state.json` and `ups-cascade.env` are `root:debug` `0640`, so members of
`debug` can read the outage history and the configuration without sudo. The script sets
the mode and group itself on every write rather than trusting the umask: the same files
are also written by `ups-cascade-shutdown`, which runs from `upsmon`, not from systemd.
The credentials (`kubeconfig`, `talosconfig`, `.ssh/`) stay `root`-only. The group is
created by the `user` role, which runs first on the Pi.

## The API VIP host route

`192.168.42.20` sits inside the Pi's own subnet, so the kernel treats it as
on-link and ARPs for it. Nothing answers: the VIP is a Cilium `LoadBalancer`
address advertised over BGP, and no host owns it at layer 2. `ip neigh` shows it
permanently `FAILED` and the packet never leaves the Pi. Without a fix the Pi
cannot reach the Kubernetes API at all, which takes out the Talos phase and boot
recovery both.

`ups-cascade-route.service` installs a `/32` with the **node addresses** as next
hops:

```sh
ip route replace 192.168.42.20/32 \
  nexthop via 192.168.42.21 nexthop via 192.168.42.22 nexthop via 192.168.42.23
```

The next hops come from `ups_cascade_nodes`, so they stay in step with the rest
of the role; `ups_cascade_api_vip` is the address itself.

### Why not via the default gateway

That was tried first (2026-08-08) and times out. `kubernetes/apps/kube-system/cilium/README.md`
has the UniFi FRR config, and it peers with the nodes:

```text
neighbor 192.168.42.21 peer-group k8s
neighbor 192.168.42.22 peer-group k8s
neighbor 192.168.42.23 peer-group k8s
```

So the gateway learns `192.168.42.20/32` with next hops on the *same* VLAN
interface the Pi is on. Routing Pi → gateway → node would need the gateway to
hairpin — receive on that interface and forward straight back out of it — which
UniFi drops. It is also a pointless detour to reach a node on the Pi's own L2
segment. Going straight to the nodes is exactly what the gateway would have done
on our behalf; Cilium's datapath handles the LB IP on any node with a local
backend, and `externalTrafficPolicy: Local` plus a `kube-apiserver` pod on every
control-plane node makes all three valid.

Verified: `curl -sk https://192.168.42.20:6443/version` returns `401` (reached
the apiserver, rejected for lack of credentials) with either a single node or all
three as next hops.

### The tradeoff

Static ECMP has **no liveness detection**. If a node is down, the flows hashed to
it blackhole rather than failing over, where a BGP-learned route would have been
withdrawn. This is tolerable here and deliberate: the Pi only needs the API during
the Talos phase, when all three nodes are still up, and during boot recovery,
which waits for all three `Ready` before doing anything. A failure degrades into
`force_shutdown_all`, which is safe. Do not "improve" this by pointing it at a
single node — that trades a third of the flows for all of them.

The unit alone is not sufficient. NetworkManager owns the link on the Pi
and flushes routes it does not manage whenever it reactivates a connection, so a
switch reboot or a cable flap would silently drop the route and only a reboot
would bring it back. A dispatcher script at
`/etc/NetworkManager/dispatcher.d/50-ups-cascade-route` re-asserts it on every
`up` and `dhcp4-change`. It is installed only if the dispatcher directory exists,
so hosts on dhcpcd or systemd-networkd get the unit and nothing else.

Both `ups-cascade.service` and `ups-cascade-recover.service` declare `Wants=` and
`After=` on the route unit, so they start after its first attempt. They don't wait for
it to succeed: after a power cut the switch comes up later than the Pi, and without a
link the kernel refuses the route (`Nexthop has invalid gateway`). The unit then retries
every 10 s until the link is up. The recovery polls the API anyway.

Note this affects the VIP only. The node addresses `192.168.42.21-23` that
`talosctl` uses are ordinary L2 hosts and must not be routed.

## Name the credentials explicitly

Every `kubectl` and `talosctl` invocation passes `--kubeconfig` / `--talosconfig`
rather than relying on the environment, and `preflight` aborts if either file is
unreadable. This is not belt-and-braces, it is a scar.

On 2026-08-09 a full Phase 7 run failed because `TALOSCONFIG` did not survive the
hop from systemd through the daemon into the shell script. `talosctl` fell back to
`$HOME/.talos/config`, systemd services have no `$HOME`, and every call died with
`failed to open config file "": $HOME is not defined`. Three nodes were told to
shut down and none did.

It was invisible for two reasons, both now fixed:

- `shutdown_nodes` ran every call under `|| true` and emitted
  `talos_shutdown_issued` unconditionally, so the log claimed success.
- `ceph_mounts_on_node` swallowed the same failure into an empty result, which the
  mount gate read as "no Ceph mounts". **The gate protecting the cluster from the
  documented Ceph deadlock was passing because the command was broken.** It now
  fails closed: an unreadable node counts as not-clear.

The general lesson, which cost three separate bugs in one run: **a zero exit
status from a command that only queues work proves nothing.** `talosctl shutdown`
behind `|| true`, `midclt call` without `-j`, and `talosctl mounts` failing into
silence all reported success while doing nothing. Where the design verifies
independently — polling apid for `nodes_down`, polling ssh for `nas_down` — it
caught the failure; where it trusted an exit code, it did not.

## Credentials

Three secrets reach the Pi at provision time and never at runtime:

- `TALOSCONFIG` and `KUBECONFIG` — pulled from OpenBao `deedee/talos`, mirroring
  the `bao kv get` pattern in `devenv.nix`. Requires `VAULT_TOKEN` in the
  environment; the role asserts on it.
- `ups_cascade_nas_private_key` — the private key authorised for
  `truenas_admin@nas-k8s.internal`. Stored as `UPS_CASCADE_NAS_PRIVATE_KEY` in
  OpenBao `deedee/ansible/nut` (read by the first play of `site.yaml`) and mapped
  to its real name in `group_vars/nut/main.yaml`, like the `nut` passwords. The
  role asserts it is set and writes it to
  `/var/lib/ups-cascade/.ssh/id_ed25519` (0600). The matching public key and the
  passwordless sudo rule for `midclt call system.shutdown` are configured on the
  TrueNAS side by hand.

The NAS **host** key is not a secret: `ups_cascade_nas_host_key` in
`group_vars/nut/main.yaml` pins it, the role writes it as the whole
`/var/lib/ups-cascade/.ssh/known_hosts` on every run, and the orchestrator
connects with `StrictHostKeyChecking=yes`. Its first ssh to the NAS happens mid
power cut, so it must not trust whatever key answers then. Changing
`ups_cascade_nas_host` or reinstalling TrueNAS means updating the pin
(`ssh-keyscan -t ed25519 <host>`, fingerprint checked on the NAS console with
`ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`).

The Pi therefore holds cluster-admin, Talos `os:admin` and NAS shutdown rights.
It is the most privileged host on the network, and that is the standing cost of
this design.

## Credential check

The cascade runs a couple of times a year, so broken credentials would otherwise be
found mid power cut. `ups-cascade-check.timer` runs `ups_cascade.py check` hourly
(`ups_cascade_check_interval`), and the role runs it once at the end of every apply,
right after writing fresh credentials. It changes nothing and writes
`/run/prometheus-node-exporter/ups_cascade.prom` for the `node_exporter` role's
textfile collector (tmpfs, its `node_exporter_textfile_directory`):

| Metric | Labels | Meaning |
| --- | --- | --- |
| `ups_cascade_check_success` | `check`, plus `file`/`cert`/`target`/`verb`/`resource` | 1 = passed |
| `ups_cascade_cert_expiry_timestamp_seconds` | `file` (talosconfig/kubeconfig), `cert` (client/ca) | `notAfter` |
| `ups_cascade_check_timestamp_seconds` | — | Last run |

Checks: both files parse and hold parsable certificates; the Talos client certificate
carries `os:admin` or `os:operator`; apid answers `version` on every node with that
node as its own endpoint (the path `force_shutdown_all` takes); the API server's
`/readyz` answers; `kubectl auth can-i` allows what the drain needs (patch nodes,
list/delete pods everywhere, get the `CephCluster`); and the NAS key authenticates.

The NAS check never runs a command there: `ssh -N` opens no session, so no command and
no forced `command=` in `authorized_keys` can run. It succeeds only if ssh logs
`Authenticated to`, which also proves the pinned host key still matches. It cannot prove
the `sudo` rule for `midclt` on the NAS; only the dry run below or a real run does.

Alerts live in `kubernetes/apps/observability/kube-prometheus-stack/prometheusrule.yaml`
(`nutpi-rules`). To renew, update `deedee/talos` in OpenBao and re-run the playbook.

## Dry run

Set `ups_cascade_dry_run: true` (or `UPS_CASCADE_DRY_RUN=1`) and the full state
machine, all timing and all logging run unchanged, while the destructive
steps are stubbed: `talos-shutdown.sh` is invoked with `--dry-run`, the PVE call, the
NAS ssh and the final `upsmon -c fsd` are skipped, and the phases that wait for something to die advance immediately
instead of burning their deadlines. Every skipped step is logged with
`reason=dry_run`.

Dry run covers the orchestrator only. `upsmon` still acts on its own when the UPS reports
LB: it halts the Pi and, with `nut_powerdown: true`, has the UPS cut its output. A second
Pi used for testing sets `nut_powerdown: false`.

This is the only way to exercise the thing without pulling the mains, which
matters for a path that runs at most a couple of times a year.

## What this role does not own

- **NUT server config** — `nut` role. Three settings there exist for this one:
  `POWEROFF_WAIT` and `ignorelb` (both under "Verify after first apply"), and
  `SHUTDOWNCMD` pointing at this role's wrapper.
- **TrueNAS** — configured by hand. Its native UPS service should be a NUT
  secondary against `nutpi` set to shut down **on low battery**, as a dead-man
  backstop for the case where the Pi itself is dead. It must not be set to
  "UPS goes on battery" with a timer: a fixed timer can fire while Talos is still
  draining, and the NFS dependency makes that actively harmful.
- **The Talos `nut-client` extension** — deliberately *not* used. It was
  evaluated and rejected: its `SHUTDOWNCMD` is locked to `/sbin/poweroff`, which
  calls `client.Shutdown()` without `force`, i.e. Talos' own uncustomisable
  simultaneous drain on all three nodes at once. That is verbatim the deadlock
  documented in `scripts/CLAUDE.talos-shutdown.md`. It would have cost a rolling
  cluster upgrade to gain a backstop that wedges.

## Verify after first apply

None of these can be checked from the repo, and each fails silently:

1. **`POWEROFF_WAIT` is set in `/etc/nut/nut.conf`.** The systemd shutdown hook
   (`/usr/lib/systemd/system-shutdown/nutshutdown`, shipped by `nut-server`)
   sources that file. Without the variable it commands the UPS off and then
   simply halts. If mains returns inside `ups.delay.shutdown` the UPS cancels the
   cut, and the Pi is left **powered but halted, with nothing to boot it** — the
   whole rack recovers except the machine that runs the cascade, and you only
   find out at the next outage. With it set, the hook sleeps: a real bank cut
   never returns from the sleep, and a cancelled one force-reboots the Pi back
   into service. The `nut` role writes it; `nut_poweroff_wait` is the knob.
2. **Killpower is actually wired.** `upsmon` must write `POWERDOWNFLAG` and
   `/usr/lib/systemd/system-shutdown/nutshutdown` must run `upsdrvctl shutdown`.
   If it is not hooked up the bank is never cut, `shutdown.return` never happens,
   and nothing comes back when mains returns.

   **Verified on hardware 2026-08-09**: unplugged, `upsmon -c fsd`, `ups.status`
   showed `FSD`, the Pi halted within seconds, the UPS cut the bank a few seconds
   later, and everything powered back on when mains was restored. Verified again on
   Debian 2026-12-31, at the end of a full cascade. Note this only
   works **on battery** — with mains present `shutdown.return` re-energises
   immediately, so testing it on line power proves nothing.
3. `ups.conf` has `ignorelb`, `override.battery.charge.low` and
   `override.battery.runtime.low = 0`. `upsc server-room-rack driver.flag.ignorelb`
   should be set, `battery.charge.low` should read `nut_battery_charge_low` and
   `battery.runtime.low` 0, and neither appears in `upsrw` any more (overrides
   are immutable, which is the point). Without `ignorelb` these overrides would
   change only the reported value and the device's runtime-based LB would still
   rule. Note that any real `ups.conf` change needs a genuine restart of
   `nut-driver@server-room-rack`: `nut-driver-enumerator` only reconciles
   *sections*, so in-section edits never reach a running driver
   (networkupstools/nut#2410). The `nut` role's handler does this.

   Do **not** add `allow_killpower` to `ups.conf` — it was tried and removed on
   2026-08-08. `main()` unconditionally resets
   `dstate_setinfo("driver.flag.allow_killpower", "0")` *after* the config is
   parsed (drivers/main.c:2398 in v2.8.1), so it can never read `1`, and
   `main_arg()` skips flag vars when `reload_flag` is set so a reload cannot
   apply it either. It is also unnecessary: `upsdrvctl shutdown` runs the driver
   with `-k`, which dials the running instance over the socket protocol and
   sends `SET driver.flag.allow_killpower 1` followed by
   `INSTCMD driver.killpower` (main.c:1916-1943). The shutdown path arms the flag
   itself, so `upsc ... driver.flag.allow_killpower` reading `0` at rest is
   correct and expected.
4. **BIOS "power on after AC loss"** on all three Talos nodes *and* the NAS. A
   flawless shutdown that needs four power buttons pressed is a poor outcome.
   Confirmed 2026-08-09 on all four. **Check it again after every BIOS reset or CPU
   swap**: on 2026-12-31 the NAS stayed off because a CPU swap had reset it.
5. **BIOS "power on after AC loss" on the PVE host** (MS-01) too, or its guests,
   the claude VM among them, stay off after an outage. Confirmed 2026-12-31.
6. The NAS accepts the provisioned key and the sudo rule. Note `system.shutdown`
   takes a **mandatory reason** since TrueNAS 25.04, and plain `midclt call`
   returns a job id and exits 0 even when the job then fails validation — hence
   `-j` in `ups_cascade_nas_shutdown_cmd`.
7. `systemctl start ups-cascade-recover` with no marker set logs
   `recover_skipped` and exits 0.
8. Run once with `ups_cascade_dry_run: true` and read the resulting log.

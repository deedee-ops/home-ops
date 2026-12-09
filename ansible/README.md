# Ansible

Provisioning for plain (non-Talos) machines: the `vps` group (`mandark`) and the
`nut` group (`nutpi`). The VPS gets the unprivileged user, a swapfile, Tailscale, Docker
and its compose stacks, and the RustDesk server keypair. The Pi owns the UPS over USB and
orchestrates the ordered shutdown of the rest of the homelab; it gets the same unprivileged
user and sshd lockdown, with the user in a `debug` group that can read its diagnostics.

## Usage

```sh
cd ansible
export ANSIBLE_USER_PASSWORD='...'    # login + sudo password for the unprivileged user
export VAULT_TOKEN='...'              # OpenBao, see "Secrets"

ansible-playbook site.yaml -e vps_host=mandark                  # vps group, from a tailnet device
ansible-playbook site.yaml -e vps_host=mandark --check --diff   # dry run
ansible-playbook site.yaml --limit nut
```

`vps_host` has no default and must be passed for the `vps` plays; `--limit nut`
skips them, so it is not needed there.

The control node needs the `community.docker` collection (bundled with
`pkgs.ansible`, otherwise `ansible-galaxy collection install -r
requirements.yaml`), `passlib`, which `password_hash` requires on Python 3.13+,
and the `bao` CLI.

## Inventory

Per-host settings live in `inventory/hosts.yaml`, shared ones in
`inventory/group_vars/<group>/`. Anything without a default fails the run when
missing, rather than silently provisioning something half-configured.

| Variable | Default | Purpose |
| --- | --- | --- |
| `vps_host` | — | Address to connect to: the public IP on day zero, then the tailnet name |
| `vps_root_domain` | — | `ROOT_DOMAIN` in the stacks' `.env` |
| `vps_authorized_keys` | — | Authoritative content of the user's `authorized_keys` |
| `docker_compose_stacks` | `[]` | Directory names under `../docker` to deploy |
| `vps_user` | `ajgon` | Unprivileged user to create and connect as |
| `vps_root_user` | `root` | Bootstrap user, used only until `vps_user` exists |
| `vps_port` | `22` | SSH port |
| `nut_authorized_keys` | — | Authoritative content of the Pi user's `authorized_keys` |
| `nut_user` | `ajgon` | Unprivileged user on the Pi, connected as and managed |

## Connection user

`site.yaml` opens with a key-based `ssh` probe as `vps_user`. If it answers, the play
connects as that user and escalates with `sudo`; if it does not — a fresh box, or one
where the key is not installed yet — it falls back to `vps_root_user` and skips
escalation, since a minimal image may not even have `sudo`. The same command therefore
works on day zero and on every run after it.

The `user` role switches the live connection to the unprivileged user as soon as the
keys are in place, so everything after that point, including the sshd lockdown, runs
through `sudo` and proves it works.

## Secrets

No secret is kept in git, encrypted or not. Each group has one KV v2 entry in OpenBao
(`openbao_addr`, `inventory/group_vars/all/`), named by `openbao_secrets_path` in its
`group_vars/<group>/main.yaml`. The first play of `site.yaml` (tagged `always`) reads it
on the control node with the `bao` CLI and `$VAULT_TOKEN` and keeps it as the
`openbao_secrets` fact; `main.yaml` maps each key to the variable a role expects, so you
can see which secret feeds what without reading OpenBao.

| Path | Keys |
| --- | --- |
| `deedee/ansible/vps` | `TAILSCALE_AUTH_KEY`, `RUSTDESK_PRIVATE_KEY`, `RUSTDESK_PUBLIC_KEY` |
| `deedee/ansible/nut` | `NUT_ADMIN_PASSWORD`, `NUT_PRIMARY_PASSWORD`, `NUT_SECONDARY_PASSWORD`, `UPS_CASCADE_NAS_PRIVATE_KEY` |

```sh
bao kv get deedee/ansible/vps
bao kv patch deedee/ansible/vps TAILSCALE_AUTH_KEY=-                 # value from stdin
bao kv patch deedee/ansible/vps RUSTDESK_PRIVATE_KEY=@id_ed25519     # value from a file
```

Neither group is on the path that brings OpenBao itself back (NAS, borg restore, the
`openbao` stack and its `UNSEAL_KEY`), so reading their secrets from it is not circular.

## Roles

### user

Creates the user, sets its password from `$ANSIBLE_USER_PASSWORD` (hashed on the control
node with a salt derived from the user name, so re-runs are idempotent), grants sudo that
**requires that password** via `/etc/sudoers.d/<name>`, and writes `authorized_keys`.
The same file sets `timestamp_timeout=0`, so the password is asked on every `sudo`, not
cached: Raspberry Pi OS ships `timestamp_type=global` (`010_global-tty`), which would
otherwise let every session of the user, including non-interactive ssh, reuse one
password entry for 15 minutes. Ansible is unaffected, it passes the password on each
`become`.

The hash uses `user_password_rounds` (5000, glibc's default for sha512-crypt). Left
unset, `password_hash` with passlib picks 656000 rounds, which costs 8 s per hash on the
Pi 2, and `pam_unix` hashes twice before it even prompts: every `sudo` took ~24 s and
Ansible gave up waiting for the prompt after 12 s.

Then it hardens sshd through a `/etc/ssh/sshd_config.d/` drop-in — `PermitRootLogin no`,
`PasswordAuthentication no` — and reloads rather than restarts, so live sessions survive.
Hardening refuses to run with no authorized key, which would lock everyone out. Packages in
`user_remove_packages` are removed: on the Pi that is `avahi-daemon`, the mDNS responder the
image ships (UDP 5353), which nothing uses there - the Pi is reached as `nutpi.internal` through
UniFi DNS. `libnss-mdns` stays; without the daemon it fails over to DNS for `.local` names.

Groups in `user_extra_groups` are created as regular groups when missing, so don't list
one a package creates later (`nut`, `docker`): those must be system groups, and the
package's `adduser --system` refuses an existing regular group.

On the Pi the role runs **first** and puts the user in `debug`, which the later roles use
for read-only access: an ACL on the `/etc/nut` files that hold no credentials (not
`upsd.users` or `upsmon.conf`), and group ownership of `/etc/ups-cascade` and
`/var/lib/ups-cascade` (credentials there stay `root`-only). It is deliberately not the
`nut` group: that one reaches the driver socket in `/run/nut` and the UPS USB device,
which is enough to switch the whole rack off. The Pi user already exists (it comes with
the image and is the one ansible connects as), so there is no bootstrap fallback like the
VPS has.

| Variable | Default | Purpose |
| --- | --- | --- |
| `user_password` | — | From `$ANSIBLE_USER_PASSWORD` |
| `user_authorized_keys` | `[]` | Authoritative — keys not listed are removed |
| `user_extra_groups` | `[]` | Created if missing, appended, never replaces existing membership |
| `user_password_rounds` | `5000` | sha512-crypt rounds of the password hash |
| `user_shell` | `/bin/bash` | Login shell |
| `user_harden_ssh` | `true` | Write the sshd drop-in |
| `user_remove_packages` | `[]` | Packages removed from the host (the Pi drops `avahi-daemon`) |

The user is deliberately **not** in the `docker` group: socket access to a root daemon is
root, which would make the sudo password decorative. Use `sudo docker`, or set
`docker_users` if you disagree.

### swapfile

Gives the VPS headroom beyond its physical RAM: allocates `/swapfile`, formats it,
activates it and writes the `/etc/fstab` entry so it comes back after a reboot. The path
is a literal, not a variable — one swapfile per host at the conventional location is the
whole feature.

Changing `swapfile_size` rebuilds the file, because the kernel pins the extent map of an
area in use and it cannot be resized in place. The `swapoff` that precedes the rebuild
fails if the swapped-out pages no longer fit in RAM; that failure is deliberate, since the
alternative is the OOM killer picking a victim mid-play.

The role refuses to run on a btrfs or zfs root: `fallocate` produces a file those
filesystems cannot serve as swap (btrfs needs nocow and no compression, zfs deadlocks
under memory pressure), and the failure would otherwise surface as an obscure `swapon`
error rather than a clear one.

| Variable | Default | Purpose |
| --- | --- | --- |
| `swapfile_size` | `1G` | Anything `human_to_bytes` accepts; a change rebuilds the file |

### tailscale

Installs `tailscale` from its own apt repository, pinned to `tailscale_version`. Renovate
tracks that version through the `ghcr.io/tailscale/tailscale` image, the same dependency
as `docker/tailscale` on the NAS, so both move in one PR. A pinned version never moves on
an apt upgrade.

The first run logs in with `tailscale_auth_key` — a tagged, preauthorized, single-use key
minted by opentofu, stored in OpenBao. Once logged in, the node identity lives in
`/var/lib/tailscale` and the key is never used again; a spent key in OpenBao is harmless.

The tailnet has Tailnet Lock on, so the key must be **signed before it goes into
OpenBao** — an unsigned key joins the node locked out. On a signing device (liadtop, work):

```sh
tofu output -raw tailscale_mandark_auth_key | xargs tailscale lock sign \
  | bao kv patch deedee/ansible/vps TAILSCALE_AUTH_KEY=-
```

Keys expire 7 days after they are minted. To rebuild the VPS later, or after losing
`/var/lib/tailscale`, remove the old `mandark` device from the tailnet, mint a fresh key with
`tofu apply -replace=tailscale_tailnet_key.mandark`, sign it and put it in OpenBao as above.

Every run then applies the preferences with `tailscale set`, so changing them in the inventory
is enough.

| Variable | Default | Purpose |
| --- | --- | --- |
| `tailscale_version` | pinned | Apt package version, leading `v` stripped |
| `tailscale_auth_key` | `""` | First login only; required while logged out |
| `tailscale_advertise_tags` | `[]` | Must match the tags of the auth key |
| `tailscale_accept_routes` | `false` | Install subnet routes (needed to reach the LAN) |
| `tailscale_accept_dns` | `true` | Use the tailnet DNS config |
| `tailscale_auto_update` | `false` | Self-updates; off so `tailscale_version` holds |
| `tailscale_relay_server_port` | `""` | UDP peer relay port; empty disables |
| `tailscale_ssh_only` | `false` | Drop `tailscale_ssh_port` on every interface but `tailscale_ssh_interface` and `lo` |
| `tailscale_ssh_port` | `22` | sshd port to restrict |
| `tailscale_ssh_interface` | `tailscale0` | The only interface ssh is accepted on |

With `tailscale_ssh_only`, once the node is up the play probes ssh on the node's tailnet address
**from the control node**, moves its own connection there and only then closes the port - a
control node outside the tailnet fails the play with public ssh still open. The rule is an
nftables table of its own (`inet ssh_tailnet`, `/etc/ssh-tailnet.nft`), loaded at boot by
`ssh-tailnet.service`; `nftables.service` stays disabled, as its stock config flushes the whole
ruleset (docker's and tailscaled's rules included). To undo it on the box:
`sudo systemctl disable --now ssh-tailnet`.

On `mandark` (see `group_vars/vps/main.yaml`) the node is `tag:edge`, accepts routes, does
**not** accept DNS (the tailnet DNS server, blocky, is outside what `tag:edge` may reach), runs
a peer relay on UDP 40000 and takes ssh only over the tailnet: day zero runs against the public
IP, every run after that from a tailnet device with `-e vps_host=mandark`. Break-glass is the
DigitalOcean Recovery Console (password login); the web Droplet Console connects over public ssh
and no longer works.

### docker

Installs `docker-ce`, `containerd.io` and the compose and buildx plugins, writes
`/etc/docker/daemon.json` (validated with `dockerd --validate`) and enables the service.
Everything is distribution agnostic except the repository setup, which is dispatched on
`ansible_facts['os_family']` to `tasks/repository/<family>.yaml`; adding `RedHat.yaml` is
enough to support that family.

Each name in `docker_compose_stacks` maps to a directory under `../docker`. The whole
directory is copied to `/opt/stacks/<stack>/` — config files included, since the compose
files mount them — then a `.env` is written from `docker_compose_env` merged with
`docker_compose_secret_env` (mode `0600`, `no_log`), and the stack is brought up. Networks
in `docker_compose_networks` are created first: the stacks declare them `external: true`,
so compose will not create them and `up` would fail.

| Variable | Default | Purpose |
| --- | --- | --- |
| `docker_compose_stacks` | `[]` | Directories under `../docker`; empty skips the whole step |
| `docker_compose_dir` | `/opt/stacks` | Where projects are synced to |
| `docker_compose_env` | `DATA_DOCKER_DIR`, `ROOT_DOMAIN` | Non-secret compose variables |
| `docker_compose_secret_env` | `{}` | Merged into `.env`, kept out of logs |
| `docker_compose_networks` | `internal` | Created if missing before any stack starts |
| `docker_users` | `[]` | Users added to the `docker` group |
| `docker_daemon_config` | log rotation, `live-restore` | `/etc/docker/daemon.json`; `{}` skips |

### rustdesk

Writes the RustDesk server keypair (`id_ed25519`, `id_ed25519.pub`) into
`<DATA_DOCKER_DIR>/rustdesk`, owned by the container user. It runs before the `docker` role,
which starts the stack, so `hbbs` reuses the identity every client already pins
(`-k _`) instead of generating a new one. Take them from the old server's data directory
the first time, and keep them in OpenBao.

| Variable | Default | Purpose |
| --- | --- | --- |
| `rustdesk_private_key` | `""` | Content of `id_ed25519`, from OpenBao |
| `rustdesk_public_key` | `""` | Content of `id_ed25519.pub`, from OpenBao |
| `rustdesk_data_dir` | `<DATA_DOCKER_DIR>/rustdesk` | Must match the stack's volume |

### asn_firewall

Restricts ports to the prefixes announced by given ASNs, fetched from RIPEstat into one
ipset per ASN. Fail-closed: if the fetch fails the sets keep their last contents — empty
on a fresh box — so ports stay closed rather than open. A boot unit enforces the rules
before the network comes up, a timer refreshes prefixes hourly, and `netfilter-persistent`
keeps them across reboots. Ports that are not listed are untouched.

```yaml
asn_firewall_rules:
  - asn: 123
    ports: [5, 6]
  - asn: 456
    ports: [6, 7]
    proto: udp   # optional, defaults to tcp
```

A port listed under several ASNs accepts traffic from all of them: the chain is built per
protocol/port, with every matching ASN's accept emitted before that port's single `DROP`.
`proto` is part of the key, so `tcp/6` and `udp/6` stay independent. Sets belonging to
ASNs you remove are destroyed on the next refresh.

The rules are installed twice, because a port can be served two ways:

- **`INPUT`** (chain `ASN-FW`) — services listening on the host. Matched on `--dport`,
  allowed traffic is accepted.
- **`DOCKER-USER`** (chain `ASN-FW-FWD`) — published container ports. That traffic is
  DNAT'd and forwarded, so it never reaches `INPUT`. Matched on
  `conntrack --ctorigdstport`, because by then the packet carries the container's port
  rather than the published one. Allowed traffic only returns: an accept here would end
  the whole `FORWARD` traversal and skip docker's own isolation rules.

The `DOCKER-USER` half is scoped to the WAN interface, so container egress and
container-to-container traffic crossing the same chain are not mistaken for inbound
connections. Docker never flushes `DOCKER-USER`, so the rules survive a docker restart.

Everything in `asn_firewall_trusted_sources` returns from both chains before any `DROP`
can match, so loopback, LAN and docker bridge traffic is never filtered.

| Variable | Default | Purpose |
| --- | --- | --- |
| `asn_firewall_rules` | AS16342 → 80, 443 tcp | ASN → ports pairs |
| `asn_firewall_trusted_sources` | loopback, RFC1918, link-local, ULA | Never filtered |
| `asn_firewall_wan_interface` | detected from the default route | Scopes the `DOCKER-USER` rules |
| `asn_firewall_refresh_calendar` | `hourly` | systemd `OnCalendar` for refreshes |

Inspect the live state on the host with `/usr/local/sbin/asn-firewall.sh status`. Note
that `netfilter-persistent save` snapshots all live rules, docker's included.

### nut

Installs Network UPS Tools, points the `usbhid-ups` driver at the PowerWalker VI 750 R1U
over USB, and runs `upsmon`. The `nut` group (`nutpi`) runs in `netserver` mode: it owns
the UPS and serves its status on the LAN so other machines can attach as `secondary`
clients.

The UPS itself is not parameterised — `ups.conf.j2` names it `server-room-rack` and pins
the `0764:0601` USB IDs, `upsd.conf.j2` listens on `0.0.0.0:3493`, and `upsd.users.j2`
declares a fixed three-account block. There is one UPS and it is not moving; a variable
per field would only be a second place to edit.

The driver runs with `ignorelb`: the UPS's own `LB` flag is dropped and the driver raises
`LB` itself once `battery.charge` falls below `nut_battery_charge_low`. Left alone, this UPS
raises `LB` from its HID status bits at `battery.runtime <= 300`, a reading that is
quantised to 60 s steps, jumps around, and with today's load and battery can be crossed a
few minutes into an outage, mid-drain. `upsmon` (and the NAS, a secondary) would then shut
down and cut the bank with Ceph mounts live. The firmware rejects writes to both thresholds,
so `ignorelb` with `override.battery.charge.low` is the only way to move the trigger;
`override.battery.runtime.low = 0` takes runtime out of it. The overrides make both
variables read-only in `upsrw`, which is intended. Keep `nut_battery_charge_low` below
`ups_cascade_fsd_charge` (the `ups-cascade` role asserts it), so in a healthy run the
cascade has already shut the servers down and declared FSD before `LB` appears; `LB` is the
backstop for when the orchestrator is dead.

`SHUTDOWNCMD` and `POWERDOWNFLAG` are hardcoded in `upsmon.conf.j2`, pointing at
`/usr/local/sbin/ups-cascade-shutdown` and `/etc/killpower`. The wrapper is deployed by
`ups-cascade`; the two roles have to agree on those paths, so they are literals in both
rather than a variable in one.

The three `upsd` accounts — `admin` (SET + instcmds), `upsmon` (primary), `secondary` —
take their passwords from OpenBao `deedee/ansible/nut` (mapped in
`group_vars/nut/main.yaml`) exactly like the vps group — nothing in git. The role
asserts `nut_monitor_password` is non-empty before doing anything.

| Variable | Default | Purpose |
| --- | --- | --- |
| `nut_mode` | `standalone` | `standalone`, or `netserver` to serve secondaries |
| `nut_battery_charge_low` | `15` | `battery.charge` below which the driver raises `LB` |
| `nut_admin_password` | — | upsrw/upscmd admin, from `NUT_ADMIN_PASSWORD` |
| `nut_monitor_password` | — | primary upsmon, from `NUT_PRIMARY_PASSWORD` |
| `nut_secondary_password` | — | secondary clients, from `NUT_SECONDARY_PASSWORD` |

Who actually attaches as a secondary:

- **The NAS** — TrueNAS' own UPS service, configured by hand in its UI, set to shut down
  on low battery. It is a dead-man backstop only; in the normal case `ups-cascade` shuts
  it down first, by SSH, well before `LB`.
- **The Talos nodes** — *nothing*. The `siderolabs/nut-client` extension was evaluated and
  rejected: its `SHUTDOWNCMD` is locked to `/sbin/poweroff`, which triggers Talos' own
  uncustomisable simultaneous drain on all three nodes and deadlocks Ceph exactly as
  `scripts/CLAUDE.talos-shutdown.md` documents. They are driven from the Pi instead.

### node-exporter

Installs Debian's `prometheus-node-exporter` (without the `-collectors` package and its
timers) on `:9100`, scraped by the cluster's Prometheus as `job="node-exporter"`. Its
textfile collector reads `node_exporter_textfile_directory/*.prom`, which is how
`ups-cascade` publishes its credential check. The directory is on tmpfs
(`/run/prometheus-node-exporter`, recreated by tmpfiles at boot): the timers below rewrite their
files every minute, and on ext4 that alone was a few hundred MiB a day on the SD card. The files
are regenerated within minutes of a boot (the credential check 10 minutes after).

With `node_exporter_systemd_unit_include` set the systemd collector is enabled for matching units
only, so their state can be alerted on.

| Variable | Default | Purpose |
| --- | --- | --- |
| `node_exporter_textfile_directory` | `/run/prometheus-node-exporter` | Textfile directory (tmpfs), also for `ups-cascade` |
| `node_exporter_systemd_unit_include` | `""` | Regex of units for the systemd collector; empty disables it |
| `node_exporter_rpi_throttled` | `false` | Publish the Raspberry Pi firmware's under-voltage and throttling flags |
| `node_exporter_nut_ups` | `""` | NUT UPS (on the local `upsd`) whose readings to publish; empty disables it |

With `node_exporter_rpi_throttled` a timer runs `vcgencmd get_throttled` every minute and writes
`rpi_throttled{flag, when}` (`when="now"` or `"since_boot"`) to the textfile directory. The
`since_boot` bits are sticky until the next reboot, so a dip shorter than a scrape is still seen;
the kernel's own `node_hwmon_in_lcrit_alarm_volts` only shows the live state. Both minute timers
run with `LogLevelMax=notice`, so systemd's start/finish lines for every run stay out of the
(persistent) journal; the scripts' own errors are logged at warning.

With `node_exporter_nut_ups` another timer reads `upsc <ups>@localhost` every minute and writes
`nut_battery_*`, `nut_input_*`, `nut_ups_load_percent`, `nut_ups_status{flag}` (one series per
`ups.status` flag), `nut_ups_info` and `nut_ups_up` (0 when `upsd` does not answer). Debian packages
no NUT exporter, and a one-minute resolution is enough for load and runtime trends; the cascade
itself polls `upsc` on its own and does not depend on this. `output.voltage` is left out: the
PowerWalker reports a bogus ~11 V there.

### ups-cascade

Runs on the Pi alongside `nut`. Polls `upsc`, and when the UPS has been on battery past a
ride-through window, shuts the homelab down in dependency order — Talos, then the NAS —
then hands back to stock `upsmon` for the Pi's own shutdown and the UPS power cut.

Ordering is not a preference. The Talos nodes mount 28 NFS shares from the NAS, so the NAS
cannot go first; the switch carries all NUT traffic and the Pi coordinates everything, so
the Pi goes last. The four UPS outlets are a single non-switchable bank, so the final power
cut takes the switch and the ISP router with it.

It ships a systemd daemon (`ups-cascade.service`), a boot-recovery unit
(`ups-cascade-recover.service`) that uncordons the nodes once Ceph is serving again, the
`upsmon` `SHUTDOWNCMD` wrapper, and a JSON Lines event log at
`/var/lib/ups-cascade/events.jsonl` that doubles as the battery calibration dataset. It
also deploys `scripts/talos-shutdown.sh`, which it invokes with `--ups`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `ups_cascade_ride_through` | `60` | Seconds on battery before the cascade starts |
| `ups_cascade_ol_stable` | `30` | Seconds of restored mains required to abort |
| `ups_cascade_talos_deadline` | `420` | Hard cap on the Talos phase |
| `ups_cascade_nodes_down_deadline` | `120` | Wait for nodes to stop answering on `:50000` |
| `ups_cascade_nas_deadline` | `300` | Wait for the NAS to stop answering on `:22` |
| `ups_cascade_abort_cooldown` | `900` | After an abort, re-triggers run straight through |
| `ups_cascade_recover_deadline` | `1200` | Boot recovery gives up after this |
| `ups_cascade_dry_run` | `false` | Run the state machine, stub every destructive call |
| `ups_cascade_check_interval` | `hourly` | `OnCalendar` of the credential check |
| `ups_cascade_nodes` | blossom/bubbles/buttercup | Name → address, used when the API is down |
| `ups_cascade_nas_user` | `truenas_admin` | SSH account on the NAS |
| `ups_cascade_nas_shutdown_cmd` | `sudo midclt call system.shutdown` | Run over SSH |
| `ups_cascade_nas_private_key` | — | SSH key for the NAS, from `UPS_CASCADE_NAS_PRIVATE_KEY` |
| `ups_cascade_nas_host_key` | — | Pinned `<type> <base64>` host key of the NAS, written as `known_hosts` |

Paths (`/var/lib/ups-cascade`, `/usr/local/lib/ups-cascade`, `/etc/ups-cascade`) and the
Ceph namespace are constants in the tasks and in `ups_cascade.py`, not variables.

Every threshold above is provisional until a real discharge curve exists.
**`ansible/roles/ups-cascade/README.md` is the design document** — the power topology, the
battery budget, why the Pi's shutdown is left to stock `upsmon`, why aborting stops at the
point of no return, and the list of things that fail silently and must be verified on the
host after the first apply.

```sh
export VAULT_TOKEN='...'              # OpenBao: group secrets + the Talos credentials
ansible-playbook site.yaml --limit nut
```

## Linting

`ansible-lint` runs as a pre-commit hook whenever anything under `ansible/` changes,
scoped to this directory because a repo-wide run trips over the kubernetes manifests.
`.ansible-lint` selects the `production` profile and skips the `yaml` rule, which the
repo-wide `yamllint` hook already covers; `.yamllint` exists only to keep ansible-lint off
the repo-wide config, which it rejects.

```sh
# from the repo root
ansible-lint -c ansible/.ansible-lint --yamllint-file ansible/.yamllint ansible
```

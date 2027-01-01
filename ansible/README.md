# Ansible

Provisioning for plain (non-Talos) machines: the `vps` group (`mandark`), the `nut`
group (`nutpi`), the `proxmox_backup` group (`pbs`, Proxmox Backup Server) and the `proxmox_ve`
group (`proxmox`, Proxmox VE), and the `tailscale_router` group (`tailgate`, a VM on it: the
second Tailscale subnet router next to the NAS). The VPS gets the
unprivileged user, a swapfile, Tailscale, Docker and its compose stacks, and the
RustDesk server keypair. The Pi owns the UPS over USB and orchestrates the ordered
shutdown of the rest of the homelab; it gets the same unprivileged user and sshd
lockdown, with the user in a `debug` group that can read its diagnostics.

## Usage

```sh
cd ansible
export ANSIBLE_USER_PASSWORD='...'    # login + sudo password for the unprivileged user
export VAULT_TOKEN='...'              # OpenBao, see "Secrets"

ansible-playbook site.yaml --limit vps -e vps_host=mandark                  # from a tailnet device
ansible-playbook site.yaml --limit vps -e vps_host=mandark --check --diff   # dry run
ansible-playbook site.yaml --limit nut
ansible-playbook site.yaml --limit proxmox_backup
ansible-playbook site.yaml --limit proxmox_ve
ansible-playbook site.yaml --limit tailscale_router
```

`vps_host` has no default and must be passed for the `vps` plays; `--limit nut`
skips them, so it is not needed there.

The control node needs the `community.docker` collection (bundled with
`pkgs.ansible`, otherwise `ansible-galaxy collection install -r
requirements.yaml`), `passlib`, which `password_hash` requires on Python 3.13+,
and the `bao` CLI.

## Inventory

Per-host settings live in `inventory/hosts.yaml`, shared ones in
`inventory/group_vars/<group>/`. `proxmox` is a parent group: what every Proxmox product
needs (root login, CA trust, LB routes) is in `group_vars/proxmox`, the product groups
(`proxmox_backup`, `proxmox_ve`) hold only what differs. Anything without a default fails the run when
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
| `nut_user` | `ajgon` | Unprivileged user on the Pi, connected as and managed |
| `pbs_authorized_keys` | — | Keys added to root's `authorized_keys` on the PBS host |
| `pve_authorized_keys` | — | Keys added to root's `authorized_keys` on the PVE host |
| `proxmox_product` | — | `pbs` or `pve`: which Proxmox product the host runs |
| `homelab_ca_certificate` | in `group_vars/all` | PEM of the homelab root CA (EC384), for `ca_trust` |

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

Groups without `openbao_secrets_path` skip that play. So does a run given
`-e '{"openbao_secrets": {...}}'`, which is how to test with stand-in values.

Keys shared with other groups or the cluster have their own path, read by the same play
for groups that name them in `openbao_shared_secrets_paths` (`{name: path}`) and kept as
`openbao_shared_secrets.<name>.<KEY>`; `-e '{"openbao_shared_secrets": {...}}'` skips it.
`deedee/external/email` (the Migadu account) is one: smtp-relay reads it too, so the login,
host, port and TLS mode change in one place.

| Path | Keys |
| --- | --- |
| `deedee/ansible/vps` | `TAILSCALE_AUTH_KEY`, `RUSTDESK_PRIVATE_KEY`, `RUSTDESK_PUBLIC_KEY` |
| `deedee/ansible/nut` | `NUT_ADMIN_PASSWORD`, `NUT_PRIMARY_PASSWORD`, `NUT_SECONDARY_PASSWORD`, `UPS_CASCADE_NAS_PRIVATE_KEY` |
| `deedee/ansible/pbs` | `PBS_OIDC_CLIENT_ID`, `PBS_OIDC_CLIENT_SECRET`, `PBS_S3_ACCESS_KEY`, `PBS_S3_SECRET_KEY`, `PBS_S3_BUCKET` |
| `deedee/ansible/pve` | `PVE_OIDC_CLIENT_ID`, `PVE_OIDC_CLIENT_SECRET`, `PVE_PBS_ENCRYPTION_KEY` (key file JSON) |
| `deedee/ansible/tailgate` | `TAILSCALE_AUTH_KEY` |
| `deedee/external/email` (shared, `proxmox`) | `SMTP_HOST`, `SMTP_PORT`, `SMTP_SECURITY` (`starttls`/`tls`), `SMTP_USERNAME`, `SMTP_PASSWORD`, `SMTP_FROM` |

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
cached: a `timestamp_type=global` drop-in, as Raspberry Pi OS ships (`010_global-tty`), would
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

### security_upgrades

Daily `unattended-upgrades` from the security suite only (the defaults also take Debian's point
releases, Ubuntu's release pocket and ESM), on the `vps` and `tailscale_router` groups and on `nut` hosts with
`security_upgrades_enabled: true`. Debian and Ubuntu only: Raspbian has no security suite. It
never reboots: `security_upgrades_*` metrics report the last run and a pending reboot, unless
`security_upgrades_metrics` is `false` (`mandark`, which nothing scrapes). A failed
`apt-get update` counts as a failed run.

### system_upgrade

`vps`, `nut` and `tailscale_router`. `apt-get update` and a full-upgrade on every run: every package from every configured
repository, Docker Engine included, within the installed release (a new Ubuntu or Debian release
is never installed). Tailscale stays at its pin.

So a run on an up-to-date `master` updates everything on the host, the versions Renovate merged
included. When a reboot is pending, the last play says why and asks; anything but `y` leaves it for
later.

- `ansible-playbook site.yaml --limit vps -e vps_host=mandark`: also Tailscale and the compose
  stacks. Monthly, as nothing reports that `mandark` is behind.
- `ansible-playbook site.yaml --limit nut`: also `talosctl` and `kubectl`. When an alert or the audit
  asks for it, never during a power cut: the UPS is not watched while NUT upgrades or the Pi reboots.
  After the reboot the play runs the UPS cascade check and fails if any part of it does.
- `ansible-playbook site.yaml --limit tailscale_router`: also Tailscale. When an alert asks for it, and
  only while the NAS router is up: the tailnet fails over to it during the restart.

### proxmox_disks

PVE only. The disk layout is per host (`inventory/hosts.yaml`), the role holds none of it:

- `proxmox_disks_drop_root_thinpool`: removes the installer's thin pool (`pve/data`) and
  the storage on it (`local-lvm`), then grows `pve/root` over all free space of the VG
  (`lvextend --resizefs`, online). Swap stays.
- `proxmox_disks_lvmthin`: one LVM-thin storage per whole disk. The disk gets a GPT with
  one LVM partition, a VG, and a thin pool over all of it (metadata 1% of the disk, at
  most 16 GiB, as PVE's own disk API sizes it), then the PVE storage. The storage ID may
  be the installer's `local-lvm`: it is removed with the old pool and added again on the
  new one, so PVE's defaults keep working. PVE's API is not used for this because it names
  the VG and pool after the storage ID.

Devices are given as `/dev/disk/by-id/` paths, since `nvme0n1`/`nvme1n1` can swap between
boots. A disk already holding the wanted VG and pool is left alone. Anything else on it
(partitions, filesystems, other VGs), and thin volumes in the installer's pool, are listed
and the run waits for `yes` (once for all hosts; `-e proxmox_disks_confirmed=true` for
non-interactive runs, no TTY answers no). A disk with something mounted, active swap, the
root VG, or a VG reaching onto another disk fails the run instead.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_disks_drop_root_thinpool` | `false` | Drop `pve/data` and grow root |
| `proxmox_disks_root_vg` / `_root_lv` / `_root_thinpool` | `pve` / `root` / `data` | Installer layout |
| `proxmox_disks_lvmthin` | `[]` | `storage`, `vg`, `thinpool`, `device` (by-id), optional `content` (`rootdir,images`) |
| `proxmox_disks_confirmed` | `false` | Skip the confirmation prompt |

### proxmox_network

Network layout per host (`inventory/hosts.yaml`), the role holds none of it.

- `proxmox_network_interfaces` pins NIC names to MACs, in the same systemd `.link` files the
  PVE installer writes (`/usr/local/lib/systemd/network/50-pmx-<name>.link`), so a name
  survives slot, driver and kernel changes. A renamed NIC only gets its name on the next
  boot; until then the role stops before touching the bridges.
- `proxmox_network_vlans`: one bridge per VLAN, `vmbr<vlan>`, on a pinned NIC, tagged
  (`nic0.3`) or as the port's native VLAN (`untagged: true`). VMs attach to the bridge (a
  VM in two VLANs gets two NICs), so moving a VLAN to another NIC is one line here and
  invisible to the VMs. Only the VLAN with an `address` has the host on it (VLAN 42); the
  others carry VM traffic only, so the PVE UI and ssh are not on the Home/IoT networks.

The role owns `/etc/network/interfaces` (network changes made in the PVE UI are reverted on
the next run); `interfaces.d` stays sourced for `lb_routes`. A change is applied from a
detached `systemd-run` unit (`proxmox-network-apply`): it swaps the file and runs
`ifreload -a`, and unless ansible reconnects and the gateway answers within
`proxmox_network_rollback_timeout` (120 s), it restores the previous file and reloads again.
Tested with a wrong gateway: the run fails and the host is back on the old config after 2
minutes. ifupdown2's own syntax check is weak (it rejects PVE's `bridge-fd 0`, misses
unknown keywords), so only its invalid-value errors stop the run; the rollback covers the rest.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_network_interfaces` | `[]` | `name`, `mac` of each physical NIC |
| `proxmox_network_vlans` | `[]` | `vlan`, `interface`, optional `untagged`, `address`, `gateway` (one), `comment`, `bridge` |
| `proxmox_network_rollback_timeout` | `120` | Seconds before an unconfirmed change is rolled back |

### ssh_access

The Proxmox hosts (PBS, PVE) are run as root, as Proxmox expects (`root@pam`
in the web UI, root ssh between PVE cluster nodes), so there is no unprivileged user and
no `sudo`. The role runs first, in a play with `gather_facts: false`, and makes sure the
connection user can log in with a key:

1. A key based `ssh` probe from the control node (`BatchMode`, `accept-new`, so a fresh
   box's host key gets recorded).
2. If the probe fails, `pause` asks for the password once for the whole play, listing the
   hosts that need it, and the role logs in with it. ansible-core's default
   `password_mechanism` (`ssh_askpass`) handles this; `sshpass` is not needed.
3. `ssh_access_authorized_keys` are **added** to the user's `authorized_keys`. Keys already
   there are kept, unlike the `user` role: on PVE root's file is a symlink into `/etc/pve`
   holding the other cluster nodes' keys. pmxcfs refuses chmod/chown, which
   `ansible.posix.authorized_key` does on every write, so a small script appends the missing
   keys (matched by their base64 body) through the symlink instead.
4. The password is dropped, the connection reset, and a no-op command proves the key login.
5. Only then sshd is switched to keys only (`/etc/ssh/sshd_config.d/99-home-ops.conf`:
   `PermitRootLogin prohibit-password`, no password or keyboard-interactive auth), reloaded,
   and the key login is proven again. From then on step 2 cannot help: a host that lost its
   keys needs the console (or `ssh_access_disable_password: false` before it happens).
   The web UI's `root@pam` password login is PAM, not sshd, and keeps working.

In `--check` the keys are not installed, so the password stays in use for the rest of
the run.

| Variable | Default | Purpose |
| --- | --- | --- |
| `ssh_access_authorized_keys` | `[]` | Keys to add; empty fails the run |
| `ssh_access_disable_password` | `true` | Make sshd accept keys only |

### proxmox_repositories

Swaps the enterprise apt repositories, which answer `401` without a subscription and
break every `apt update`, for the no-subscription ones, as the Proxmox docs describe. The
enterprise `.sources` files are conffiles of the product package, so they get
`Enabled: false` in place instead of being deleted, and dpkg leaves them alone on
upgrades. The no-subscription repository is written as a deb822
`/etc/apt/sources.list.d/<name>.sources`. What each product needs lives in
`vars/main.yaml`, keyed by `proxmox_product`. PVE also disables the installer's enterprise
Ceph repository (`ceph.sources`); there is no Ceph on the host, so nothing replaces it.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_product` | — | Selects the repositories in `vars/main.yaml` |
| `proxmox_repositories_suite` | the Debian codename | `Suites:` of the added repositories |

### proxmox_fake_subscription

Hides the "No valid subscription" dialog with
[pve-fake-subscription](https://github.com/Jamesits/pve-fake-subscription): a Python script
and a daily timer that write a fake, locally valid subscription cache
(`/etc/proxmox-backup/subscription` on PBS, `/etc/subscription` on PVE). It changes no
system file and works across Proxmox updates. The `.deb` is downloaded on the host into
`/var/cache/pve-fake-subscription`, checked against the pinned sha256 and installed; its
postinst starts the timer and writes the cache right away. The role then asserts the
product reports the subscription as active. `shop.maurer-it.com`, where the key would be
checked, is pointed at `127.0.0.1` in `/etc/hosts`.

Don't press **Check** on the Subscription page: it drops the cache and shows the host as
unlicensed until the next timer run. The fake key gives no access to the enterprise
repository, hence `proxmox_repositories`. To undo: `apt purge pve-fake-subscription`.

Renovate bumps `proxmox_fake_subscription_version` and `_sha256` together (custom
manager in `.renovate/customManagers.json5`, keyed on `digest=sha256` in the annotation),
taking the new digest from the release's `sha256sum.txt`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_product` | — | Selects the status check in `vars/main.yaml` |
| `proxmox_fake_subscription_version` | pinned | Release tag |
| `proxmox_fake_subscription_sha256` | pinned | sha256 of the release `.deb` |
| `proxmox_fake_subscription_block_shop` | `true` | Point `shop.maurer-it.com` at localhost |

### ca_trust

Adds CA certificates to the system trust store: each entry of `ca_trust_certificates`
becomes `/usr/local/share/ca-certificates/<name>.crt`, and a handler runs
`update-ca-certificates` (flushed at the end of the role, so later roles already trust
it). Everything that uses the OpenSSL default store picks it up: curl, apt, Python, and
the Proxmox daemons for outgoing TLS (S3 datastores, remotes). The `proxmox_backup` group
installs `homelab_ca_certificate`, the EC384 root that also goes into `CA_BUNDLE` and
Talos' `TrustedRootsConfig`; keep the copies in step when it is ever replaced.

Removing an entry does not remove its file: delete it by hand and rerun
`update-ca-certificates`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `ca_trust_certificates` | `{}` | Name → PEM certificate |

### lb_routes

The Cilium LoadBalancer IPs (`192.168.42.0/26`) are advertised over BGP only and nothing
answers ARP for them, but they sit inside VLAN 42's own `/24`. Any host there - VM or bare
metal - treats them as on-link, ARPs, and fails with "no route to host" after ~3 s. Hosts
on other VLANs are fine, the gateway routes for them. Via the same-VLAN gateway does not
work either (UniFi drops the hairpin), so the role adds a `/32` per IP with the node
addresses as ECMP next hops, the same fix `ups_cascade` uses for the API VIP:

```sh
ip route replace 192.168.42.30/32 nexthop via 192.168.42.21 dev nic0 nexthop via ...
```

It is an ifupdown2 `post-up`/`pre-down` pair in `/etc/network/interfaces.d/lb-routes`, a
second `iface` stanza that ifupdown2 merges into the main one, so `/etc/network/interfaces`
(which the Proxmox UI rewrites) stays untouched and the route comes back on boot and
`ifup`. A change is applied with `ifreload -a`, which never takes the link down, and the role
checks with `ip route get` that each IP goes through a node.

Static next hops have no liveness detection; `net.ipv4.fib_multipath_use_neigh=1` makes the
kernel skip a next hop whose ARP entry failed, so a dead node stops getting new flows.
Only list services with `externalTrafficPolicy: Cluster` (any node serves them), e.g.
envoy-internal `.30` / external `.31`; kube-api `.20` is fine too (apiserver on every node),
`Local` ones like jellyfin `.35` or blocky `.53` are not. `group_vars/proxmox` routes `.30`:
`id.ajgon.casa` (OIDC) and every LAN route.

| Variable | Default | Purpose |
| --- | --- | --- |
| `lb_routes_destinations` | `[]` | LoadBalancer IPs to route |
| `lb_routes_nexthops` | `[]` | Node addresses, required when there are destinations |
| `lb_routes_interface` | default route interface | Interface of the stanza and the next hops |

### proxmox_oidc

An OpenID Connect realm against pocket-id, plus pre-created admin users, so the first
login already lands as a full admin without a pause or a manual step. A user
`<name>@<realm>` that exists before its first login simply logs in: the realm
authenticates, the user record and its ACLs are whatever the role created. With
`proxmox_oidc_autocreate: false` nobody else gets in, whoever the IdP lets through.

`group_vars/proxmox` sets the realm `ajgon.casa` (dots are allowed in realm names) with
`username-claim preferred_username`, so pocket-id's `ajgon` becomes `ajgon@ajgon.casa`,
and lists the admins. Each product has its own pocket-id client
(`kubernetes/apps/security/pocket-id/clients`, callback `https://<host>.ajgon.casa`), so
the client id and secret live in the product group, both read from OpenBao (the operator
does not store the secret in the cluster; the id, `status.clientID`, is kept next to it).

The username claim decides who someone is on the box. pocket-id runs with
`allowOwnAccountEdit: true`, so a user can rename themselves; the client only admits the
`admins` group, which bounds that to people who are admins anyway. `sub` would be immune,
at the cost of UUID user names.

PBS has no user groups, so there is no groups-claim mapping; admins get `Admin` on `/`
one by one, on PVE `Administrator` (no groups-claim either, for the same list on both).
The realm is compared with `openid show` (root only, it includes the secret;
all of it runs under `no_log`) and only changed fields are updated. Two PBS quirks: the
username claim cannot be updated (the role fails and says to delete the realm), and any
update that does not repeat `--default true` clears the default flag, so the role always
repeats it. Users and ACLs are only added: removing an admin from the list leaves the user.

The redirect URI is the browser's origin, so the client's callback has to match how the
UI is opened (`https://pbs.ajgon.casa`, not `:8007`).

On PVE the realm is managed with `pveum realm add|modify` and read with `pvesh get
/access/domains/<realm>`, which includes `client-key`; booleans come back as `0`/`1` and
unset fields are left out, cleared ones are sent as `--delete`. The username claim is
fixed at creation there too.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_oidc_realm` | — | Realm name, the `@<realm>` part of user ids |
| `proxmox_oidc_issuer_url` | — | `https://` issuer |
| `proxmox_oidc_client_id` | — | Client id |
| `proxmox_oidc_client_secret` | — | Client secret |
| `proxmox_oidc_username_claim` | `preferred_username` | Claim used as user name; fixed at creation |
| `proxmox_oidc_scopes` | `email`, `profile` | Requested scopes (`openid` is implied) |
| `proxmox_oidc_default` | `true` | Preselect the realm on the login page |
| `proxmox_oidc_autocreate` | `false` | Create unknown users on login |
| `proxmox_oidc_comment` | `""` | Realm comment |
| `proxmox_oidc_admins` | `[]` | `{name, email}` (email optional): user + admin role on `/` |

### proxmox_acme

Registers an ACME account against OpenBao's `pki_int` mount
(`https://bao.ajgon.casa/v1/pki_int/acme/directory`, no external account binding, no terms
of service), so certificates chain to the homelab root `ca_trust` installs. In PBS the
directory is a property of the account, and account names allow no spaces, hence
`openbao`. The directory is fixed at registration: if it differs, the role fails and says to
deactivate the account; the contact is updated in place.

With `proxmox_acme_domains` (per host in `hosts.yaml`) the node gets those domains with the
built-in `standalone` plugin: HTTP-01, PBS listens on `:80` only while an order runs, so
the name has to resolve to the host from OpenBao (the NAS). The role orders a certificate
(`acme cert order --force`; without it PBS only orders when renewal is due) when the
one served does not chain to the system store, has expired or misses a domain, or when the
domains changed, then checks `:8007` serves a certificate that verifies for the first
domain. Renewal is PBS' own: `proxmox-backup-daily-update.timer` renews once two
thirds of the lifetime have passed (half for certificates under 10 days). OpenBao issues
~32-day certificates, so that is every ~3 weeks, ~10 days before expiry. The alerts warn at
7 days and turn critical at 3.

PVE works the same through `pvesh`: the account is cluster wide (`/cluster/acme/account`),
the domains are node config (`acme`, `acmedomain0..4`, written to the node's real name, as
`/nodes/localhost` only works for reads). The certificate is checked in
`/etc/pve/local/pveproxy-ssl.pem` (missing while pveproxy serves the self-signed
`pve-ssl.pem`), ordered with `--force 1`, served on `:8006`, and renewed by
`pve-daily-update.timer`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_acme_account` | — | Account name (`[A-Za-z0-9_][A-Za-z0-9._-]*`) |
| `proxmox_acme_directory` | — | ACME directory URL |
| `proxmox_acme_contact` | — | Contact email of the account |
| `proxmox_acme_domains` | `[]` | Certificate names (max 5); empty registers the account only |

### proxmox_notifications

Sends notifications through an SMTP endpoint (`email`), with the account from
`deedee/external/email`, straight to the mail provider rather than through the in-cluster
smtp-relay (Proxmox must still mail while the cluster is down). The built-in
`default-matcher` routes to the local sendmail (`mail-to-root`), which delivers nowhere; the
role points it at the endpoint and has it match `proxmox_notifications_severities` only
(warning and error by default; successful GC/verify runs are info, and job failures are
also alerted on by Prometheus). The password is read from `notifications-priv.cfg`, as
the API never returns it (`/etc/pve/priv/notifications.cfg` on PVE).

PVE's API rejects `--port` on create (it arrives as a string), so the endpoint is created
with the server, sender, mode and recipients only and then updated with the rest.

`proxmox-backup-manager notification target test email` (PBS) or `pvesh create
/cluster/notifications/targets/email/test` (PVE) sends a test mail.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_notifications_endpoint` | `email` | Endpoint name |
| `proxmox_notifications_smtp_host` | — | SMTP server |
| `proxmox_notifications_smtp_port` | `587` | Port |
| `proxmox_notifications_smtp_security` | `starttls` | `starttls`, `tls` or `insecure` |
| `proxmox_notifications_smtp_username` | `""` | Login; empty sends without auth |
| `proxmox_notifications_smtp_password` | `""` | Password |
| `proxmox_notifications_from` | — | From address |
| `proxmox_notifications_mailto` | `[]` | Recipients |
| `proxmox_notifications_severities` | warning, error | Severities the default matcher sends |

### proxmox_upgrade

Upgrades the packages unattended once a week (`proxmox-upgrade.timer`): PBS on Tuesday, PVE
on Thursday, so a bad update shows up on PBS first. It runs `apt-get update` and
`full-upgrade`, keeps locally changed config files, and removes old kernels (the two newest,
the running and the pinned one stay). The apt suites name the Debian release, so a major
upgrade (PVE 10, PBS 5) never happens on its own. A run that would remove the product's own
packages fails before it changes anything.

**It never reboots.** When the next boot would start another kernel than the running one
(newest installed, or the one pinned with `proxmox-boot-tool kernel pin`), Prometheus alerts
and the reboot is done by hand. A second timer publishes this and the last run's result every
5 minutes to the node exporter's textfile directory (`proxmox_upgrade_*`); the alerts are
`proxmox-upgrade-rules` in kube-prometheus-stack.

`systemctl start proxmox-upgrade.service` upgrades now, `journalctl -u proxmox-upgrade.service`
shows what a run did, `systemctl disable --now proxmox-upgrade.timer` stops the upgrades until the
next playbook run.

| Variable | Default | Purpose |
| --- | --- | --- |
| `proxmox_product` | — | Selects the packages that must stay, in `vars/main.yaml` |
| `proxmox_upgrade_calendar` | `Tue 10:00 Europe/Warsaw` | `OnCalendar` of the upgrade; keep clear of the backup jobs |
| `proxmox_upgrade_textfile_directory` | `/run/prometheus-node-exporter` | Same as `node_exporter_textfile_directory` |

### pve_pbs

PVE backups to PBS. Runs in the PVE play and does the PBS half through `delegate_to:
pve_pbs_host`, so one run sets up both ends.

- **PBS**: user `pve@pbs` (no password, token only) and token `pve@pbs!pve`, both with
  `DatastoreBackup` on every listed datastore (a token gets the intersection of its own and
  its user's ACLs). PBS generates the secret and shows it once, so it goes straight into PVE's
  storage config (`/etc/pve/priv/storage/<id>.pw`) and nowhere else. A new secret is made
  when the token is missing, a storage has none or is not active, or with
  `-e pve_pbs_rotate_token=true`; rotation uses the API's `--regenerate`, which keeps the ACLs.
  A rebuilt PVE therefore just gets a fresh secret.
- **Storages** `pbs-<datastore>` against `pve_pbs_server`, all encrypted client side with
  `pve_pbs_encryption_key`. No fingerprint is pinned: the PBS certificate chains to the
  homelab root (`ca_trust` runs first), and a pinned fingerprint would break on every ACME
  renewal. The key is compared with `/etc/pve/priv/storage/<id>.enc` and replaced when it
  differs; backups made with the old key need the old key to restore.
- **Pools and jobs**: one pool per storage and a job `backup-<pool>` that backs up the pool's
  guests to it. A guest's pool is its backup class: put a VM in `persistent` (mirrored
  offsite) or `ephemeral` (NAS only). Retention is the PBS prune job's (`keep-all` on the
  PVE side; `DatastoreBackup` cannot prune anyway). Guests that never need a backup go in a
  pool of `pve_pbs_nobackup_pools` (`throwaway`): no job, and `PVEGuestNotInBackupJob` skips it.
  A guest in no pool at all is not backed up either, but alerts.

The encryption key is created once with `proxmox-backup-client key create --kdf none pve.key`
and kept in OpenBao and offline outside the homelab: without it the backups are unreadable,
even with PBS and the mirror intact. `proxmox-backup-client key show pve.key` prints the
fingerprint to compare with `encryption-key` in `/etc/pve/storage.cfg`.

| Variable | Default | Purpose |
| --- | --- | --- |
| `pve_pbs_host` | — | Inventory name of the PBS host |
| `pve_pbs_server` | — | Name PVE connects to, as in the PBS certificate |
| `pve_pbs_user` / `pve_pbs_token` | `pve@pbs` / `pve` | PBS user and token name |
| `pve_pbs_encryption_key` | — | Key file JSON, shared by all storages |
| `pve_pbs_rotate_token` | `false` | Replace the token secret even when it works |
| `pve_pbs_storages` | `[]` | `{storage, datastore, pool}` plus overrides of `pve_pbs_job_defaults` |
| `pve_pbs_nobackup_pools` | `[]` | Pools created without a job, for throwaway guests |
| `pve_pbs_job_defaults` | 05:00, snapshot, keep-all | `schedule`, `mode`, `prune_backups`, `notes_template` |

### pve_lab

Isolated networks and an API user for short-lived test VMs, so tests need neither root on PVE nor
VLANs on the home network. Runs after `pve_pbs`, which creates the pool.

- **Bridge** `lab`: VLAN-aware, without a physical port, in `/etc/network/interfaces.d/lab`
  (`proxmox_network` owns the main file). Every VLAN tag on it is a separate network, so a test may even
  reuse the addresses of the real ones. The only way out is a VM that has a second NIC elsewhere: the
  `claude` VM is the lab's router (`pve_vm_list`, NIC without a tag = all VLANs).
- **Storage** `lab-iso`: a directory for the lab's ISOs and disk images, apart from the ISOs in `local`.
- **User** `agent@pve`, no password. It manages the VMs of the pool `throwaway`, and may use `local-lvm`,
  `lab-iso` and the `lab` bridge, nothing else: other guests and the `vmbr*` bridges are out of reach.
  A permission beyond these fails the run.

The API token is made by hand, once. PVE shows the secret only then; hand it over as
`agent@pve!lab=<secret>`:

```sh
pveum user token add agent@pve lab --privsep 0
```

`--privsep 0` gives the token the permissions of its user. Later runs leave the token alone. The user is
shared by all agents: a token per agent can be revoked on its own, but each one manages every VM in the pool.

| Variable | Default | Purpose |
| --- | --- | --- |
| `pve_lab_bridge` / `_bridge_vids` / `_bridge_mtu` | `lab` / `2-4094` / `9000` | The bridge |
| `pve_lab_user` | `agent@pve` | User of the API token |
| `pve_lab_pool` | `throwaway` | Pool whose VMs it manages |
| `pve_lab_storage` | `local-lvm` | Storage of the VM disks |
| `pve_lab_images_storage` / `_images_dir` | `lab-iso` / `/var/lib/lab-iso` | Storage of ISOs and disk images |
| `pve_lab_images_role` | `LabImages` | PVE role that allows uploads to it |

### pve_vm

VMs on PVE, declared per host in `pve_vm_list`. Runs after `pve_pbs`, whose pools it needs: a
VM's `pool` is its backup class (`persistent`, `ephemeral`, `throwaway`).

- **ISOs**: `pve_vm_isos` entries (`url`, `checksum`) are downloaded into the `local` ISO
  directory and checked against the pinned checksum. Pin a release URL, never a `latest` one.
- **Cloud images**: `pve_vm_images` entries work like ISOs, but go to `pve_vm_image_dir`. A new VM
  with `image` gets a copy of it as `scsi0`, grown to `disk`, and a cloud-init drive with
  `cloud_init`: `user`, `ssh_keys`, `ip` (CIDR), `gateway`, `nameserver`, optional `searchdomain`. It needs no
  installer. Both only matter at creation: changing them later does nothing to an existing VM.
- **New VM**: q35, OVMF without pre-enrolled Secure Boot keys, EFI vars and `scsi0`
  (discard, iothread, ssd) on `pve_vm_storage`, VirtIO NICs with fixed MACs. Ballooning is
  off unless `balloon` sets a minimum memory (MiB).
  It boots from the disk and falls back to `ide2`, which holds `iso` while that's set and
  stays an empty CD drive otherwise. It starts once after creation (`start`); later runs never
  start or stop a VM.
- **Existing VM**: name, cores, memory, balloon, CPU type, OS type, onboot, agent, description,
  NICs and the CD are corrected in place. Changes that need a reboot stay pending in PVE until the
  guest restarts. The disk only grows (a smaller `disk` fails), and the VM is moved to its
  pool. A vmid that belongs to a guest with another name fails instead of rewriting it.

Drop `iso` from a VM once it's installed: the next run empties its CD drive.

| Variable | Default | Purpose |
| --- | --- | --- |
| `pve_vm_isos` | `[]` | `{url, checksum}` of installer images |
| `pve_vm_iso_storage` / `pve_vm_iso_dir` | `local` / `/var/lib/vz/template/iso` | Where ISOs go |
| `pve_vm_images` | `[]` | `{url, checksum}` of cloud images |
| `pve_vm_image_dir` | `/var/lib/vz/import` | Where cloud images go |
| `pve_vm_storage` | `local-lvm` | Storage of VM disks |
| `pve_vm_list` | `[]` | `{vmid, name, pool, disk (GiB), networks: [{bridge, mac, mtu}], iso, image, cloud_init, description}` plus overrides of `pve_vm_defaults` |
| `pve_vm_defaults` | 2 cores, 2048 MiB, `host`, `l26`, onboot, agent, start | `cores`, `memory`, `balloon`, `cpu`, `ostype`, `onboot`, `agent`, `start` |

### pbs_s3

PBS only (PVE backs up through PBS). Configures an S3 endpoint for S3-backed datastores:
the homelab S3 server on the NAS, as endpoint `homelab` in `group_vars/proxmox_backup`,
named after the role rather than the server so it survives a change of S3 implementation.
Host and region are plain variables there, the access key, secret key and bucket come from
OpenBao. TLS is verified against the system store, so `ca_trust` has to run first.

The CLI can create endpoints but not update them, and the API leaves the secret key out,
so the role parses the endpoint's section of `/etc/proxmox-backup/s3.cfg` (root only, under
`no_log`), creates it with `s3 endpoint create` when missing and otherwise sends only the
changed fields through the local API (`proxmox-backup-debug api set /config/s3/<id>`, what
the web UI does). Every run ends with `s3 check <id> <bucket>`, which fails on wrong
credentials, region or bucket.

| Variable | Default | Purpose |
| --- | --- | --- |
| `pbs_s3_id` | — | Endpoint id, referenced by datastores |
| `pbs_s3_endpoint` | — | `https://host[:port]` |
| `pbs_s3_region` | `""` | Region of the S3 server |
| `pbs_s3_path_style` | `true` | `https://host/bucket` addressing instead of virtual hosts |
| `pbs_s3_access_key` | — | Access key |
| `pbs_s3_secret_key` | — | Secret key |
| `pbs_s3_bucket` | — | Bucket the access check runs against |

### pbs_datastore

PBS only. S3-backed datastores (`pbs_datastore_list` in `group_vars/proxmox_backup`) on the
`pbs_s3` endpoint and bucket, each with its local cache in `/mnt/datastore/<name>` on the root
filesystem. PBS prefixes the objects with the datastore name (`<bucket>/<name>/...`), so all
of them share one bucket. Names need at least 3 characters.

- `persistent`: guests whose backups must survive the NAS. The NAS mirrors its prefix with
  `deedee/scripts` `s3/backup` (`S3_BUCKETS=...,proxmox/persistent`) into
  `/mnt/fast/backups/s3/proxmox/persistent`, which borg takes offsite.
- `ephemeral`: guests for which the copy on the NAS is enough.

The split has to be per datastore: snapshots share the datastore's chunk store
(`<name>/.chunks`, deduplicated across all its guests and namespaces), so the objects of one
guest cannot be picked out of a datastore. A PVE backup job picks the class by its target
storage. Every guest gets its own backup group in it (`vm/<id>`, `ct/<id>`), so the list is
set once and not touched when guests come and go. A datastore dropped from the list is left
alone (remove it by hand; `--destroy-data true` also deletes its prefix in the bucket).

Datastores are always created with `--reuse-datastore`: without it a datastore recreated on
an existing prefix starts empty, although the objects are still in the bucket. PBS refuses a
prefix that still holds an `.in-use` marker, even one naming this very host; only a clean
`datastore remove` deletes the marker. After a crash or a restore from the mirror, run once
with `-e pbs_datastore_overwrite_in_use=true`, and only when no other PBS writes to the prefix.
Tested 2026-12-20: backup, NAS mirror, prefix wiped, mirror uploaded back, one run with the
flag, snapshot restored with matching checksums. The upload must set a content type, PBS
rejects objects without one:

```sh
aws --endpoint-url https://s3.ajgon.casa s3 sync --content-type application/octet-stream \
  /mnt/fast/backups/s3/proxmox/persistent s3://proxmox/persistent/
```

Backend and path cannot change on an existing datastore: the role fails and says to remove
it (the bucket keeps the data).

Next to each: garbage collection on the datastore's `gc-schedule`, a prune job
`<name>-prune` and a verify job `<name>-verify`, created when missing and otherwise
updated field by field (keep options not listed are removed).

`pbs_datastore_list` entries take `name` plus any key of `pbs_datastore_defaults` to override it:

| Key | Default | Purpose |
| --- | --- | --- |
| `name` | — | Datastore name and bucket prefix |
| `path` | `/mnt/datastore/<name>` | Local cache |
| `s3_endpoint` | `pbs_s3_id` | `pbs_s3` endpoint id |
| `s3_bucket` | `pbs_s3_bucket` | Bucket |
| `overwrite_in_use` | `pbs_datastore_overwrite_in_use`, else `false` | Take over a prefix with an `.in-use` marker |
| `gc_schedule` | `daily` | Garbage collection |
| `prune_schedule` | `daily` | Prune job |
| `prune_keep` | 7 daily, 4 weekly, 6 monthly | `keep-*` options of the prune job |
| `verify_schedule` | `weekly` | Verify job |
| `verify_ignore_verified` | `true` | Skip snapshots verified recently |
| `verify_outdated_after` | `30` | Days until a verified snapshot is verified again |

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
as `docker/tailscale` on the NAS, so both move in one PR. The pin is also written to
`/etc/apt/preferences.d/tailscale`, so an apt upgrade never moves it.

The first run logs in with `tailscale_auth_key` — a tagged, preauthorized, single-use key
minted by opentofu, stored in OpenBao. Once logged in, the node identity lives in
`/var/lib/tailscale` and the key is never used again; a spent key in OpenBao is harmless.

The tailnet has Tailnet Lock on, so the key must be **signed before it goes into
OpenBao** — an unsigned key joins the node locked out. On a signing device (liadtop, nas):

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
| `tailscale_advertise_routes` | `[]` | Subnets to route for the tailnet; switches IP forwarding on |
| `tailscale_advertise_exit_node` | `false` | Offer the node as an exit node; switches IP forwarding on |
| `tailscale_accept_dns` | `true` | Use the tailnet DNS config |
| `tailscale_auto_update` | `false` | Self-updates; off so `tailscale_version` holds |
| `tailscale_no_logs` | `false` | No log upload to Tailscale |
| `tailscale_metrics` | `false` | tailscaled's metrics in the node exporter's textfile directory, every minute |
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

`tailgate` (see `group_vars/tailscale_router/main.yaml`) is `tag:router` like the NAS and advertises the same
routes and exit node; Tailscale fails over between the two. It sits only in VLAN 2 and reaches VLAN 42
through the gateway: from inside VLAN 42 the BGP-only LoadBalancer IPs look on-link and don't answer.
Its address and DNS server (the gateway, not blocky) are static, so it works while the cluster is down.
First install, or a rebuild (then remove the old device and add `-replace=tailscale_tailnet_key.tailgate`):

```sh
tofu apply
tofu output -raw tailscale_tailgate_auth_key | xargs tailscale lock sign \
  | bao kv put deedee/ansible/tailgate TAILSCALE_AUTH_KEY=-
ansible-playbook site.yaml --limit proxmox_ve        # creates the VM
ansible-playbook site.yaml --limit tailscale_router
```

### cloud_guest

For VMs made from a cloud image: installs the QEMU guest agent and removes the passwordless sudo
cloud-init gave its user. Runs after `user`, which sets up sudo with a password. No variables.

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
`ups_cascade_fsd_charge` (the `ups_cascade` role asserts it), so in a healthy run the
cascade has already shut the servers down and declared FSD before `LB` appears; `LB` is the
backstop for when the orchestrator is dead.

`SHUTDOWNCMD` and `POWERDOWNFLAG` are hardcoded in `upsmon.conf.j2`, pointing at
`/usr/local/sbin/ups-cascade-shutdown` and `/etc/killpower`. The wrapper is deployed by
`ups_cascade`; the two roles have to agree on those paths, so they are literals in both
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

### node_exporter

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
| `node_exporter_textfile_directory` | `/run/prometheus-node-exporter` | Textfile directory (tmpfs), also for `ups_cascade` |
| `node_exporter_systemd_unit_include` | `""` | Regex of units for the systemd collector; empty disables it |
| `node_exporter_rpi_throttled` | `false` | Publish the Raspberry Pi firmware's under-voltage and throttling flags |
| `node_exporter_nut_ups` | `""` | NUT UPS (on the local `upsd`) whose readings to publish; empty disables it |
| `node_exporter_pbs_status` | `false` | Publish Proxmox Backup Server job results and certificate expiry |
| `node_exporter_pve_status` | `false` | Publish Proxmox VE guest, backup, storage, thin pool, SMART and certificate state |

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

With `node_exporter_pbs_status` a 5-minute timer runs `pbs-status`, which reads the GC, prune,
verify and sync jobs through `proxmox-backup-debug api get` (PBS has no Prometheus endpoint of its
own) and writes `pbs_job_last_run_ok{kind,id,store}` (1 only for `OK`, warnings count as 0),
`pbs_job_last_run_timestamp_seconds`, `pbs_job_next_run_timestamp_seconds`,
`pbs_certificate_expiry_timestamp_seconds` (the API certificate) and `pbs_status_up`. A job
shows its last run only after one has ended. The alerts are `pbs-rules` in kube-prometheus-stack.

With `node_exporter_pve_status` a 5-minute timer runs `pve-status` (`pvesh`, `lvs`, `smartctl`; PVE's
own metrics server only pushes to InfluxDB/Graphite) and writes:

- `pve_guest_running`, `pve_guest_onboot`, `pve_guest_in_backup_job{vmid,name,type,pool}` (templates are
  skipped; coverage from `/cluster/backup-info/not-backed-up`)
- `pve_guest_last_backup_timestamp_seconds{vmid,storage}`: newest backup per guest on every active
  storage with `backup` content (PBS included), so a stale or missing backup is seen whichever
  job or storage took it
- `pve_backup_last_task_ok` / `_timestamp_seconds`: the newest finished vzdump task
- `pve_storage_active{storage,type}`: enabled storages, e.g. PBS unreachable
- `pve_thinpool_data_ratio` / `_metadata_ratio{vg,lv}`: LVM thin pools, invisible to the filesystem
  collector (full metadata corrupts the pool)
- `pve_disk_smart_passed`, `pve_disk_nvme_critical_warning`, `_percentage_used`, `_media_errors`
  `{device,model,serial}`
- `pve_certificate_expiry_timestamp_seconds` (`pveproxy-ssl.pem`) and `pve_status_up` (0 when any
  section failed; the rest is still written)

The alerts are `pve-rules` in kube-prometheus-stack; disk space, memory and failed units come from
the stack's default node-exporter rules.

### ups_cascade

Runs on the Pi alongside `nut`. Polls `upsc`, and when the UPS has been on battery past a
ride-through window, shuts the homelab down in dependency order — Talos and Proxmox VE, then the NAS —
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
| `ups_cascade_pve_host` | `""` | Inventory name of the PVE host; empty leaves PVE out |
| `ups_cascade_pve_addr` / `ups_cascade_pve_name` | — | API address, and the certificate name checked against it |
| `ups_cascade_pve_node` | — | PVE node name (`/nodes/<node>`) |
| `ups_cascade_pve_deadline` | `300` | From the point of no return; the NAS waits for PVE this long at most |
| `ups_cascade_pve_rotate_token` | `false` | Replace the API token even when it still works |

Paths (`/var/lib/ups-cascade`, `/usr/local/lib/ups-cascade`, `/etc/ups-cascade`) and the
Ceph namespace are constants in the tasks and in `ups_cascade.py`, not variables.

Every threshold above is provisional until a real discharge curve exists.
**`ansible/roles/ups_cascade/README.md` is the design document** — the power topology, the
battery budget, why the Pi's shutdown is left to stock `upsmon`, why aborting stops at the
point of no return, and the list of things that fail silently and must be verified on the
host after the first apply.

```sh
export VAULT_TOKEN='...'              # OpenBao: group secrets + the Talos credentials
ansible-playbook site.yaml --limit nut
```

### dns_fallback

Keeps DNS working while the cluster is down, e.g. after a UPS handoff. VLANs 2, 3 and 4 get
only blocky (`192.168.42.53`) as DNS server, and the cluster announces that address over BGP.
nutpi holds the same address on `lo` all the time:

- **cluster up**: the gateway follows the BGP `/32`, nothing reaches nutpi;
- **no blocky pod ready, or the nodes are gone**: the route is withdrawn (hold time 9 s), the
  gateway treats the address as on-link in VLAN 42, ARPs for it, and nutpi answers.

Port 53 is passed on to the gateway's own resolver by nftables (DNAT and masquerade, no
daemon), so there is **no ad blocking** in that time; `BlockyReplicasCritical` fires. Everything
else sent to the address is dropped, and nutpi forwards nothing but these queries.

Hosts in VLAN 42 without a host route to blocky always get the unfiltered answer: for them the
address is on-link. To switch the fallback off: `systemctl stop dns-fallback`. Used queries:
`nft list table ip dns_fallback` (connections, not packets).

| Variable | Default | Purpose |
| --- | --- | --- |
| `dns_fallback_address` | `192.168.42.53` | The DNS server's BGP-only address |
| `dns_fallback_resolver` | `192.168.42.1` | Where the queries go |
| `dns_fallback_interface` | default route interface | Interface the queries use |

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

# DR off-site kit

What has to exist outside the server room so the homelab can be rebuilt in both DR scenarios of
[DR-PLAN](DR-PLAN.md): A (no internet, pools `fast` + `tank` survive) and B (fire, internet works). Refresh the
disk every quarter and after big UniFi or TrueNAS changes.

## KeePassXC

Already kept on several clouds and pendrives. Check that every entry below exists and is current:

- [ ] nixlab: `<host>/ageKey` of every host (and `work`'s SSH host key in its bootstrap entries)
- [ ] OpenBao: unseal key, root/admin token, devenv `VAULT_TOKEN`
- [ ] Arcane: `ARCANE_API_KEY` (secretspec) and the break-glass account
- [ ] borg: homelab passphrase + exported keyfile, NAS passphrase, BorgBase SSH key (`/config/homelab/ssh.key`)
- [ ] BorgBase login + 2FA recovery codes
- [ ] Tailnet Lock disablement secrets
- [ ] local admins: UniFi gateway, TrueNAS
- [ ] GitHub, Cloudflare, Migadu, Tailscale, DigitalOcean: logins + 2FA recovery codes (tofu in scenario B)
- [ ] Secure Boot keys (once liadtop uses Secure Boot)

## Disk / pendrive

1. ISOs
   - TrueNAS SCALE, the same or a newer version than the one that wrote the config backup
   - NixOS minimal installer
   - Raspberry Pi OS (nutpi)
2. Config backups: the latest TrueNAS config `.tar` (with the secret seed) and both UniFi backups (`.unifi`, `.unf`).
3. Git bundles: `home-ops.bundle`, `nixlab.bundle`.
4. Seed images: zot, alpine, Arcane, openbao (DR-PLAN T1).
5. The DR runbook (DR-PLAN T11), readable without any tools (markdown + PDF).

## Refresh (quarterly)

On liadtop, with the kit mounted at `$KIT`:

```sh
git -C ~/workspace/home-ops fetch origin && git -C ~/workspace/home-ops bundle create "$KIT/home-ops.bundle" --all
git -C ~/workspace/nixlab fetch origin && git -C ~/workspace/nixlab bundle create "$KIT/nixlab.bundle" --all
git bundle verify "$KIT/home-ops.bundle" && git bundle verify "$KIT/nixlab.bundle"
```

- Copy the newest files from `/mnt/fast/backups/truenas` and `/mnt/fast/backups/unifi` (liadtop keeps a synced
  copy, DR-PLAN T19).
- Copy the seed image archives from tank (DR-PLAN T1).
- Replace an ISO when TrueNAS on the NAS gets a newer version than the one on the disk.

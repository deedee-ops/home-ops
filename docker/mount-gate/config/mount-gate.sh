#!/bin/sh
# Starts containers labelled `mount-gate.datasets: <dataset>[,<dataset>...]`
# when those ZFS datasets get mounted (encrypted pool unlocked after a NAS
# reboot). Docker never retries a container whose start failed, e.g. on a
# missing bind source, and doesn't record why (no State.Error), so this is
# edge-triggered: a labelled container that is not running is armed while any
# of its datasets is unmounted, and started once all of them are mounted.
# Nothing is started for datasets that were already mounted when it was seen.
set -u

LABEL=mount-gate.datasets
INTERVAL="${MOUNT_GATE_INTERVAL:-30}"
ARMED=/tmp/armed

log() { printf '%s %s\n' "$(date -Iseconds)" "$*"; }

# The dataset is mounted somewhere in this container's namespace (host mounts
# under the rslave bind propagate here). Matches the mount source, not the
# path: the bind root itself is always listed, locked or not.
dataset_mounted() {
  awk -v ds="$1" '
    { for (i = 7; i <= NF; i++) if ($i == "-") { if ($(i + 2) == ds) found = 1; break } }
    END { exit !found }
  ' /proc/self/mountinfo
}

all_mounted() {
  for ds in $(printf '%s' "$1" | tr ',' ' '); do
    dataset_mounted "$ds" || return 1
  done
}

trap 'exit 0' INT TERM
mkdir -p "$ARMED"
log "watching containers labelled $LABEL every ${INTERVAL}s"

while :; do
  if list=$(docker ps --all --filter "label=$LABEL" --filter status=exited --filter status=created \
    --format "{{.Names}} {{.Label \"$LABEL\"}}" 2>&1); then
    printf '%s\n' "$list" | while read -r name datasets; do
      [ -n "$name" ] || continue
      if ! all_mounted "$datasets"; then
        [ -e "$ARMED/$name" ] || log "$name: waiting for $datasets"
        touch "$ARMED/$name"
        continue
      fi
      [ -e "$ARMED/$name" ] || continue
      rm -f "$ARMED/$name"
      if out=$(docker start "$name" 2>&1); then
        log "$name: $datasets mounted, started"
      else
        log "$name: $datasets mounted, start failed: $out"
      fi
    done
  else
    log "listing containers failed: $list"
  fi
  sleep "$INTERVAL" &
  wait $!
done

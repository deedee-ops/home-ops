#!/usr/bin/env bash
# Rank kopia identities by churn: bytes in files added/changed between the newest
# snapshot and the newest one at least GAP hours older (upper bound - kopia only
# uploads the changed 4M chunks of a changed file, but it ranks fine).
# Identities whose newest snapshot is older than a day are listed separately: their
# numbers are history (an app removed from the cluster, an old standalone kopia).
# usage: kopia-churn.sh [GAP_HOURS=1] [TOP_DIRS=15] [DEPTH=3]
# needs: kopia (connected, read-only is enough), jq, awk
set -euo pipefail
gap=${1:-1}
top=${2:-15}
depth=${3:-3}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

kopia snapshot list --all --json >"$tmp/snaps.json"

# "<user>@<host>:<path> <old root obj> <new root obj> <newest snapshot epoch>" per identity
jq -r --argjson gap "$gap" '
  def ts: .startTime | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601;
  group_by(.source.userName, .source.host, .source.path)[]
  | sort_by(ts)
  | last as $new
  | (map(select(ts <= ($new | ts) - $gap * 3600)) | last) as $old
  | select($old != null)
  | "\($new.source.userName)@\($new.source.host):\($new.source.path) \($old.rootEntry.obj) \($new.rootEntry.obj) \($new | ts)"
' "$tmp/snaps.json" >"$tmp/pairs"

now=$(date +%s)
while read -r id old new newest; do
  kopia diff "$old" "$new" >"$tmp/diff" 2>/dev/null || true
  stale=$(((now - newest) > 86400 ? 1 : 0))
  awk -v id="$id" -v depth="$depth" -v stale="$stale" -v newest="$newest" '
    function key(p,   n, a, i, k) {
      n = split(p, a, "/"); k = ""
      for (i = 1; i <= n && i <= depth + 1; i++) k = k (i > 1 ? "/" : "") a[i]
      return k
    }
    /^added file / {
      if (match($0, /\(([0-9]+) bytes\)$/)) {
        sz = substr($0, RSTART + 1, RLENGTH - 8) + 0
        p = substr($0, 12, RSTART - 13)
        tot += sz; by[key(p)] += sz
      }
      next
    }
    /^changed .* \(size [0-9]+ -> [0-9]+\)$/ {
      match($0, /-> [0-9]+\)$/); sz = substr($0, RSTART + 3, RLENGTH - 4) + 0
      p = substr($0, 9); sub(/ at [0-9]{4}-.*$/, "", p)
      tot += sz; by[key(p)] += sz
    }
    END {
      if (stale) { printf "STALE\t%d\t%s\t%s\n", tot, id, newest; exit }
      printf "TOTAL\t%d\t%s\n", tot, id
      for (k in by) printf "DIR\t%d\t%s\t%s\n", by[k], id, k
    }' "$tmp/diff"
done <"$tmp/pairs" >"$tmp/result"

h() { numfmt --to=iec --suffix=B --padding=8; }
echo "== churn per identity over ${gap}h (bytes in added/changed files)"
grep '^TOTAL' "$tmp/result" | sort -t$'\t' -k2,2nr | cut -f2,3 | while IFS=$'\t' read -r b id; do
  printf '%s  %s\n' "$(echo "$b" | h)" "$id"
done
echo
echo "== top ${top} directories (depth ${depth})"
grep '^DIR' "$tmp/result" | sort -t$'\t' -k2,2nr | head -n "$top" | cut -f2- | while IFS=$'\t' read -r b id d; do
  printf '%s  %s  %s\n' "$(echo "$b" | h)" "$id" "$d"
done
echo
echo "== stale identities (newest snapshot older than 24h; delete them if the source is gone)"
grep '^STALE' "$tmp/result" | sort -t$'\t' -k4,4n | cut -f3,4 | while IFS=$'\t' read -r id d; do
  printf '%s  %s\n' "$(date -d "@$d" +%F)" "$id"
done

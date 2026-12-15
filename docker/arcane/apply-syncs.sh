#!/usr/bin/env bash
# Makes Arcane's GitOps syncs match syncs.json: imports the missing ones, patches the settings of existing ones.
# Dry run unless --apply. Needs ARCANE_API_KEY (Arcane UI: Settings -> API Keys); ARCANE_URL defaults to the LAN
# route. Runs from any machine that reaches Arcane, prints no secrets (syncs.json holds none).
# usage: apply-syncs.sh [--apply] [syncs.json]
set -euo pipefail

apply=false
if [[ ${1:-} == --apply ]]; then
  apply=true
  shift
fi
file=${1:-$(dirname "$0")/syncs.json}
url=${ARCANE_URL:-https://arcane.ajgon.casa}
: "${ARCANE_API_KEY:?set ARCANE_API_KEY}"
base=$url/api/agents/0/gitops/syncs

api() {
  curl -fsS -X "$1" -H "X-Api-Key: $ARCANE_API_KEY" -H 'Content-Type: application/json' "$base$2" ${3:+--data "$3"}
}

# settings patched on existing syncs; repository, branch, compose path and project name are only compared
patchable='{
  autoSync, syncInterval, syncDirectory, redeployPolicy,
  preDeployScriptPath: (.preDeployScriptPath // ""),
  preDeployEnv: (.preDeployEnv // ""),
  preDeployExtraMounts: (.preDeployExtraMounts // ""),
  preDeployNetworkMode: (.preDeployNetworkMode // "none"),
  preDeployRunnerImage: (.preDeployRunnerImage // "")
} + (if (.preDeployTimeoutSec // 0) > 0 then {preDeployTimeoutSec} else {} end)'

live=$(api GET '?limit=500')
rc=0
while IFS= read -r want; do
  name=$(jq -r .syncName <<<"$want")
  have=$(jq -c --arg n "$name" '.data[] | select(.name == $n)' <<<"$live")
  if [[ -z $have ]]; then
    echo "$name: missing, import"
    if $apply; then
      res=$(api POST /import "[$want]")
      jq -e '.data.failedCount == 0' <<<"$res" >/dev/null || {
        jq -r '.data.errors[]' <<<"$res" >&2
        rc=1
      }
    fi
    continue
  fi

  id=$(jq -r .id <<<"$have")
  for pair in "repository.name gitRepo" "branch branch" "composePath dockerComposePath" "projectName projectName"; do
    read -r hk wk <<<"$pair"
    h=$(jq -r ".$hk" <<<"$have")
    w=$(jq -r ".$wk" <<<"$want")
    [[ $h == "$w" ]] || {
      echo "$name: $hk is '$h', syncs.json says '$w' (not patched, recreate the sync)" >&2
      rc=1
    }
  done

  wantp=$(jq -cS "$patchable" <<<"$want")
  havep=$(jq -cS --argjson w "$wantp" "$patchable | with_entries(select(.key | in(\$w)))" <<<"$have")
  if [[ $wantp == "$havep" ]]; then
    echo "$name: up to date"
    continue
  fi
  echo "$name: patch"
  diff <(jq -S . <<<"$havep") <(jq -S . <<<"$wantp") | sed -n 's/^[<>]/  &/p' || :
  if $apply; then
    api PATCH "/$id" "$wantp" >/dev/null || rc=1
  fi
done < <(jq -c '.[]' "$file")

$apply || echo "dry run, nothing changed (--apply to change)"
exit "$rc"

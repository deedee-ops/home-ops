#!/usr/bin/env bash
# Recreates garage's layout, buckets, access keys and grants from garage.json on an empty garage (DR), or shows how
# a running one differs. Adds and updates only, never removes anything; differences it leaves alone are printed.
# The keys (id + secret) live in OpenBao, deedee/garage-keys, one field per key: "<id>:<secret>".
#
# usage: garage-setup.sh save             garage -> OpenBao (asks for the OIDC admin login); run after every key change
#        garage-setup.sh apply [--apply]  garage.json + OpenBao -> garage; dry run unless --apply
# Needs ssh + sudo on the NAS (NAS_SSH). Prints key names and ids, never secrets.
# shellcheck disable=SC2029 # ssh commands expand here on purpose
set -Eeuo pipefail
umask 077
trap 'echo "garage-setup.sh: failed at line $LINENO (exit $?)" >&2' ERR

nas=${NAS_SSH:-ajgon@nas-k8s.internal}
mount=deedee
path=garage-keys
read -ra garage_cmd <<<"${GARAGE_CMD:-docker exec -i garage /garage}"

die() {
  echo "$*" >&2
  exit 1
}

# --- on the NAS, as root ---

# payloads go through stdin: arguments would show up in the process list
api() {
  if [[ $# == 1 ]]; then
    "${garage_cmd[@]}" json-api "$1" </dev/null 2>"$dir/err"
  else
    printf '%s' "$2" | "${garage_cmd[@]}" json-api "$1" - 2>"$dir/err"
  fi || die "$1: $(tail -n 3 "$dir/err")"
}

nas_save() {
  local live name ids
  live=$(api ListKeys)
  while read -r name; do
    jq -e --arg n "$name" '.keys | has($n)' "$dir/garage.json" >/dev/null || echo "$name: not in garage.json, not saved" >&2
  done < <(jq -r '.[].name' <<<"$live")
  while read -r name; do
    mapfile -t ids < <(jq -r --arg n "$name" '.[] | select(.name == $n) | .id' <<<"$live")
    [[ ${#ids[@]} == 1 ]] || die "$name: ${#ids[@]} keys with this name in garage, expected 1"
    api GetKeyInfo "{\"id\":\"${ids[0]}\",\"showSecretKey\":true}" |
      jq -e '{(.name): (.accessKeyId + ":" + (.secretAccessKey | strings))}' >>"$dir/keys.part"
  done < <(jq -r '.keys | keys[]' "$dir/garage.json")
  jq -s add "$dir/keys.part" >"$dir/keys.json"
  chown --reference="$dir" "$dir/keys.json"
}

nas_apply() {
  local apply=$1 layout node version buckets keys info name want have id bid secret key bucket perms missing extra
  run() { # description endpoint payload
    echo "$1"
    ! $apply || api "$2" "$3" >/dev/null
  }

  layout=$(api GetClusterLayout)
  if jq -e '(.roles | length) == 0' <<<"$layout" >/dev/null; then
    node=$(api GetClusterStatus | jq -er '.nodes | if length == 1 then .[0].id else error("expected 1 node") end')
    version=$(jq '.version + 1' <<<"$layout")
    run "layout: create" UpdateClusterLayout \
      "$(jq -c --arg n "$node" '{roles: [.layout + {id: $n, tags: []}]}' "$dir/garage.json")"
    if ! $apply; then
      # garage answers nothing else before it has a layout
      echo "empty garage: --apply creates every bucket, key and grant of garage.json"
      return
    fi
    api ApplyClusterLayout "{\"version\":$version}" >/dev/null
  else
    echo "layout: exists"
  fi

  bucket_id() { jq -r --arg n "$1" '.[] | select(.globalAliases | index($n)) | .id' <<<"$buckets"; }
  buckets=$(api ListBuckets)
  while IFS= read -r want; do
    name=$(jq -r .name <<<"$want")
    have=$(bucket_id "$name")
    if [[ -z $have ]]; then
      run "bucket $name: create" CreateBucket "{\"globalAlias\":\"$name\"}"
      $apply || continue
      buckets=$(api ListBuckets)
      have=$(bucket_id "$name")
    fi
    if jq -e --argjson w "$want" '
      (.websiteAccess == ($w.websiteAccess.enabled // false)) and
      ((.websiteConfig.indexDocument // null) == ($w.websiteAccess.indexDocument // null)) and
      ((.corsRules // []) == ($w.corsRules // []))' <<<"$(api GetBucketInfo "{\"id\":\"$have\"}")" >/dev/null; then
      echo "bucket $name: ok"
    elif jq -e 'has("websiteAccess") or has("corsRules")' <<<"$want" >/dev/null; then
      run "bucket $name: set website/CORS" UpdateBucket \
        "$(jq -c --arg id "$have" '{id: $id, body: ({websiteAccess, corsRules} | del(.[] | nulls))}' <<<"$want")"
    else
      echo "bucket $name: has website/CORS settings garage.json doesn't, left alone"
    fi
  done < <(jq -c '.buckets[]' "$dir/garage.json")

  keys=$(api ListKeys)
  while read -r name; do
    id=$(jq -r --arg n "$name" '[.[] | select(.name == $n) | .id] | join(" ")' <<<"$keys")
    [[ $id != *" "* ]] || die "key $name: more than one in garage ($id)"
    key=$(jq -r --arg n "$name" '.[$n] // ""' "$dir/keys.json")
    if [[ -n $id ]]; then
      [[ $id == "${key%%:*}" ]] || echo "key $name: $id in garage, '${key%%:*}' in OpenBao: run save"
    elif [[ -n $key ]]; then
      id=${key%%:*} secret=${key#*:}
      run "key $name: import $id" ImportKey \
        "$(jq -cRs --arg i "$id" --arg n "$name" '{accessKeyId: $i, secretAccessKey: ., name: $n}' < <(printf '%s' "$secret"))"
    else
      run "key $name: NOT IN OPENBAO, create a new one: run save, then update what uses it" CreateKey "{\"name\":\"$name\"}"
      ! $apply || id=$(api ListKeys | jq -er --arg n "$name" '.[] | select(.name == $n) | .id')
    fi

    info='{"buckets":[]}'
    [[ -z $id ]] || ! jq -e --arg i "$id" 'any(.id == $i)' <<<"$keys" >/dev/null || info=$(api GetKeyInfo "{\"id\":\"$id\"}")
    while IFS=$'\t' read -r bucket perms; do
      want=$(jq -cn --arg p "$perms" '($p | split(",")) as $p | {owner, read, write} | with_entries(.value = (.key as $k | $p | any(. == $k)))')
      bid=$(bucket_id "$bucket")
      have=$(jq -c --arg n "$bucket" '[.buckets[] | select(.globalAliases | index($n)) | .permissions][0] // {}' <<<"$info")
      missing=$(jq -cn --argjson w "$want" --argjson h "$have" '$w | with_entries(.value = (.value and ($h[.key] | not)))')
      extra=$(jq -rn --argjson w "$want" --argjson h "$have" '[$h | to_entries[] | select(.value and ($w[.key] | not)) | .key] | join(",")')
      [[ -z $extra ]] || echo "key $name: has $extra on $bucket, garage.json doesn't, left alone"
      if jq -e 'any' <<<"$missing" >/dev/null; then
        run "key $name: allow $perms on $bucket" AllowBucketKey \
          "{\"bucketId\":\"$bid\",\"accessKeyId\":\"$id\",\"permissions\":$missing}"
      fi
    done < <(jq -r --arg n "$name" '.keys[$n] | to_entries[] | [.key, .value] | @tsv' "$dir/garage.json")
  done < <(jq -r '.keys | keys[]' "$dir/garage.json")

  while read -r name; do
    echo "$name: in garage, not in garage.json"
  done < <(
    api ListKeys | jq -r --slurpfile s "$dir/garage.json" '.[] | select(.name as $n | $s[0].keys | has($n) | not) | "key " + .name'
    api ListBuckets | jq -r --slurpfile s "$dir/garage.json" \
      '.[] | select(.globalAliases - [$s[0].buckets[].name] != [] or .globalAliases == []) | "bucket " + (.globalAliases[0] // .id)'
  )
  $apply || echo "dry run, nothing changed (--apply to change)"
}

# --- on the workstation ---

remote() { # runs this script's NAS part as root, with one sudo prompt
  local opts=(-t)
  [[ -t 0 ]] || opts=()
  ssh "${opts[@]}" "$nas" "sudo bash $tmp/garage-setup.sh $*"
}

main() {
  local here=${BASH_SOURCE[0]%/*} sub=${1:-} token
  case "$sub ${2:-}" in
    "save " | "apply " | "apply --apply") ;;
    *)
      sed -n 's/^# \?//; /^usage/,/apply \[/p' "${BASH_SOURCE[0]}" >&2
      exit 64
      ;;
  esac

  if [[ $sub == save ]]; then
    # before touching the NAS; the devenv VAULT_TOKEN can't write
    token=${GARAGE_BAO_TOKEN:-$(env -u VAULT_TOKEN -u BAO_TOKEN bao login -method=oidc -token-only)}
    [[ -n $token ]] || die "OpenBao login returned no token"
    # BAO_TOKEN wins over VAULT_TOKEN
    export BAO_TOKEN=$token
    echo "OpenBao login: ok" >&2
  fi
  echo "connecting to $nas (sudo may ask for the NAS password)" >&2
  tmp=$(ssh "$nas" 'umask 077; mktemp -d -p /dev/shm garage-setup.XXXXXX')
  [[ $tmp == /dev/shm/garage-setup.* ]] || die "no temporary directory on the NAS"
  trap 'ssh "$nas" "rm -rf $tmp"' EXIT
  tar -C "$here" -c garage-setup.sh garage.json | ssh "$nas" "tar -x -C $tmp"

  if [[ $sub == save ]]; then
    remote _save
    echo "keys read from garage, writing to OpenBao" >&2
    ssh "$nas" "cat $tmp/keys.json" | bao kv put -mount="$mount" "$path" - >/dev/null
    echo "saved to $mount/$path: $(bao kv get -mount="$mount" -format=json "$path" | jq -r '.data.data | keys | join(" ")')"
  else
    bao kv get -mount="$mount" -format=json "$path" | jq -e .data.data | ssh "$nas" "umask 077; cat > $tmp/keys.json"
    remote _apply "$([[ ${2:-} == --apply ]] && echo true || echo false)"
  fi
}

case ${1:-} in
  _save) dir=$(dirname "$0") && nas_save ;;
  _apply) dir=$(dirname "$0") && nas_apply "$2" ;;
  *) main "$@" ;;
esac

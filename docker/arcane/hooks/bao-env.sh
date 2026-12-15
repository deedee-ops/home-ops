#!/bin/sh
# Arcane GitOps pre-deploy hook: writes the stack's .env from OpenBao KV v2 paths (later paths win), then fails
# if compose.yaml references a plain ${VAR} that none of them set. Called by docker/<stack>/predeploy.sh, cwd is
# the project dir. Prints key names only.
# usage: bao-env.sh <path>...
set -eu
umask 077
[ $# -gt 0 ] || {
  echo "usage: $0 <kv path>..." >&2
  exit 64
}

mount=${BAO_ENV_MOUNT:-deedee}
cred=${BAO_APPROLE_DIR:-/run/bao-approle}
export VAULT_ADDR="${VAULT_ADDR:-http://openbao:8200}"

VAULT_TOKEN=$(bao write -field=token auth/approle/login \
  role_id=@"$cred/role-id" secret_id=@"$cred/secret-id")
export VAULT_TOKEN
tmp=$(mktemp ./.env.bao.XXXXXX)
trap 'rm -f "$tmp"; bao token revoke -self >/dev/null 2>&1 || :' EXIT

# double-quoted dotenv value, compose-go unescapes \\ \" \$ \n
quote() {
  printf '%s' "$1" | awk 'BEGIN { RS = "\001"; ORS = ""; o = "" } {
    for (i = 1; i <= length($0); i++) {
      c = substr($0, i, 1)
      if (c == "\\") c = "\\\\"; else if (c == "\"") c = "\\\""
      else if (c == "$") c = "\\$"; else if (c == "\n") c = "\\n"
      o = o c
    }
  } END { print "\"" o "\"" }'
}

seen=" "
rev=""
for p in "$@"; do rev="$p $rev"; done
for p in $rev; do
  json=$(bao kv get -mount="$mount" -format=json -field=data "$p")
  keys=$(printf '%s\n' "$json" | sed -n 's/^  "\([A-Za-z_][A-Za-z0-9_]*\)": .*/\1/p')
  if [ "$(printf '%s\n' "$json" | grep -c '^  "')" -ne "$(printf '%s' "$keys" | grep -c .)" ]; then
    echo "$p: key names must match [A-Za-z_][A-Za-z0-9_]*" >&2
    exit 65
  fi
  for k in $keys; do
    case $seen in *" $k "*) continue ;; esac
    seen="$seen$k "
    v=$(bao kv get -mount="$mount" -field="$k" "$p" && printf x)
    q=$(quote "${v%x}")
    printf '%s=%s\n' "$k" "$q" >>"$tmp"
  done
  printf '%s: %s\n' "$p" "$(printf '%s' "$keys" | tr '\n' ' ')"
done

missing=""
for f in compose.yaml compose.override.yaml; do
  [ -f "$f" ] || continue
  # shellcheck disable=SC2016 # literal ${VAR} references
  for k in $(sed 's/\$\$//g' "$f" | grep -o '\${[A-Za-z_][A-Za-z0-9_]*}' | tr -d '${}' | sort -u); do
    case $seen in *" $k "*) ;; *) missing="$missing $k" ;; esac
  done
done
if [ -n "$missing" ]; then
  echo "not set in OpenBao:$missing" >&2
  exit 66
fi

mv -f "$tmp" .env

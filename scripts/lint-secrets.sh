#!/usr/bin/env bash
#
# Scans the whole index (what the next commit will contain, or HEAD in CI) for secrets,
# plaintext or encrypted. A tree scan instead of `gitleaks git --staged`, so CI's
# `pre-commit run --all-files` checks everything too. Rules: .gitleaks.toml.
set -euo pipefail

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

git checkout-index --all --prefix="${tmp}/"
gitleaks dir --no-banner --redact --verbose --config "${tmp}/.gitleaks.toml" "${tmp}"

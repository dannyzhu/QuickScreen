#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
version_file="$(mktemp "${TMPDIR:-/tmp}/quickscreen-version.XXXXXX")"
trap 'rm "$version_file"' EXIT
bump=("$script_dir/bump-version.sh" --version-file "$version_file" --no-sync)

printf '1.0.98\n' > "$version_file"
code="$("${bump[@]}" --code)"
for expected in 1.0.99 1.1.0 1.1.1; do
  actual="$("${bump[@]}")"
  code=$((code + 1))
  if [[ "$actual" != "$expected" || "$(cat "$version_file")" != "$expected" ||
        "$("${bump[@]}" --code)" != "$code" ]]; then
    echo "Expected $expected ($code), got $actual in output and $(cat "$version_file") on disk" >&2
    exit 1
  fi
  echo "PASS $actual ($code)"
done

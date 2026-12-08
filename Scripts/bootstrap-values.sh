#!/bin/bash
# Fork only. Writes the secret values of a dev bootstrap file, one per line, to a new file that only the owner
# can read, so a build can be searched for them. Nothing is printed, and an unconfigured file gives no values.
#
# Usage: Scripts/bootstrap-values.sh <GeneratedBootstrapSecrets.swift> <output file>
set -euo pipefail

secrets="${1:?Pass the bootstrap secrets file.}"
output="${2:?Pass the output file.}"
repo="$(cd "$(dirname "$0")/.." && pwd)"

(umask 077 && : >"$output")
chmod 600 "$output"
[[ -f "$secrets" ]] || exit 0
grep -q 'isConfigured: Bool = true' "$secrets" || exit 0

# String literals of 8 or more characters are the values worth searching for.
# One that also appears in tracked source isn't a secret, so it's left out.
relative="${secrets#"$repo"/}"
while IFS= read -r value; do
    git -C "$repo" grep -qF -- "$value" -- ":!$relative" 2>/dev/null || printf '%s\n' "$value" >>"$output"
done < <(grep -oE '"[^"]{8,}"' "$secrets" | sed 's/^"//; s/"$//' || true)

if [[ ! -s "$output" ]]; then
    echo "error: $secrets says it's configured but has no values to search for." >&2
    exit 1
fi

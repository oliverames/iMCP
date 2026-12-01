#!/bin/bash
# Fork only. Copies the assembled engines into an iMCP Helper bundle and signs the helper again.
#
# Usage: Scripts/embed-engines.sh <iMCP Helper.app> <engines directory> [signing identity]
# The engines directory holds a "python" runtime and one folder with an engine.json per engine.
set -euo pipefail

helper="${1:?Pass the iMCP Helper app.}"
engines="${2:?Pass the engines directory.}"
identity="${3:-}"
destination="$helper/Contents/Resources/Engines"

# An engines folder with a check command beside it must be current. A stale one fails the build.
check="$(dirname "$engines")/check.sh"
if [[ -x "$check" ]]; then
    IMCP_REPO="$(cd "$(dirname "$0")/.." && pwd)" "$check" "$engines"
fi

rm -rf "$destination"
shopt -s nullglob
descriptions=("$engines"/*/engine.json)
if [[ ${#descriptions[@]} -eq 0 ]]; then
    echo "No engines in $engines; iMCP Helper carries Home only."
else
    [[ -x "$engines/python/bin/python3" ]] \
        || { echo "error: $engines has engines but no Python runtime." >&2; exit 1; }
    mkdir -p "$destination"
    ditto "$engines" "$destination"
    find "$destination" -name '__pycache__' -type d -prune -exec rm -rf {} +
    /usr/bin/jq -s '{engines: .}' "${descriptions[@]}" >"$destination/manifest.json"
    echo "Embedded ${#descriptions[@]} engine(s) in iMCP Helper."
fi

[[ -n "$identity" ]] || exit 0

# Sign the nested code first, then the helper, which seals it.
if [[ -d "$destination" ]]; then
    while IFS= read -r -d '' file; do
        if /usr/bin/file -b "$file" | grep -q 'Mach-O'; then
            codesign --force --sign "$identity" --timestamp=none "$file"
        fi
    done < <(find "$destination" -type f \( -perm -u+x -o -name '*.so' -o -name '*.dylib' \) -print0)
fi
codesign --force --sign "$identity" --timestamp=none \
    --preserve-metadata=identifier,entitlements,flags "$helper"
codesign --verify --strict "$helper"

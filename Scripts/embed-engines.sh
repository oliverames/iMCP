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

repo="$(cd "$(dirname "$0")/.." && pwd)"
shopt -s nullglob
descriptions=("$engines"/*/engine.json)

# Engines must match their pins: the check command beside the engines folder (../engines/check.sh) compares them,
# and a stale folder fails the build. Engines embedded without that check are a warning in Debug
# and stop a Release build. A folder with no engines needs no check.
if [[ ${#descriptions[@]} -gt 0 ]]; then
    check=""
    for candidate in "$(dirname "$engines")/check.sh" "$repo/../engines/check.sh"; do
        if [[ -x "$candidate" ]]; then
            check="$candidate"
            break
        fi
    done
    checked="$engines"
    # A public release embeds a copy of some engines from a folder that assemble.sh made.
    # The copy is checked by comparing it with that folder, which is checked against its pins.
    if [[ -n "${IMCP_ENGINES_SOURCE:-}" ]]; then
        for dir in "$engines"/*/; do
            name="$(basename "$dir")"
            if ! diff -rq "$dir" "$IMCP_ENGINES_SOURCE/$name" >/dev/null; then
                echo "error: $name in $engines differs from $IMCP_ENGINES_SOURCE." >&2
                exit 1
            fi
        done
        checked="$IMCP_ENGINES_SOURCE"
    fi
    if [[ -n "$check" ]]; then
        IMCP_REPO="$repo" "$check" "$checked"
    elif [[ "${CONFIGURATION:-}" == Release ]]; then
        echo "error: No engines check command (check.sh) for $engines; a Release build doesn't embed unchecked engines." >&2
        exit 1
    else
        echo "warning: Embedding the engines in $engines without checking them against their pins (no check.sh)."
    fi
fi

rm -rf "$destination"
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
# The engines get the hardened runtime too, so that nothing can attach to an engine process, which runs with the
# helper's permissions. Everything they load is signed here with the same identity, so library validation holds.
# The helper checks its own seal, these files included, before it runs an engine.
if [[ -d "$destination" ]]; then
    while IFS= read -r -d '' file; do
        if grep -q 'Mach-O' <<<"$(/usr/bin/file -b "$file")"; then
            codesign --force --options runtime --sign "$identity" --timestamp=none "$file"
        fi
    done < <(find "$destination" -type f \( -perm -u+x -o -name '*.so' -o -name '*.dylib' \) -print0)
fi

# Xcode signs the Catalyst helper with get-task-allow: the development profile adds `get-task-allow` and
# BaseEntitlements-maccatalyst.plist adds `com.apple.security.get-task-allow`. That base file also supplies
# application-identifier, which HomeKit's profile check needs, so CODE_SIGN_INJECT_BASE_ENTITLEMENTS stays on
# for the helper and a Release build removes the two keys here instead. Then no process can attach a debugger
# to the helper and use its permissions. Debug builds keep them.
entitlements_args=("--preserve-metadata=identifier,entitlements,flags")
if [[ "${CONFIGURATION:-}" == Release ]]; then
    entitlements="$(mktemp)"
    trap 'rm -f "$entitlements"' EXIT
    codesign -d --entitlements - --xml "$helper" 2>/dev/null >"$entitlements"
    plutil -lint "$entitlements" >/dev/null
    for key in get-task-allow com.apple.security.get-task-allow; do
        # PlistBuddy, because plutil reads the dots in a key as a path.
        /usr/libexec/PlistBuddy -c "Delete :$key" "$entitlements" >/dev/null 2>&1 || true
    done
    entitlements_args=("--preserve-metadata=identifier,flags" --entitlements "$entitlements")
fi
codesign --force --sign "$identity" --timestamp=none "${entitlements_args[@]}" "$helper"
codesign --verify --strict "$helper"
if [[ "${CONFIGURATION:-}" == Release ]] \
    && grep -q 'get-task-allow' <<<"$(codesign -d --entitlements - --xml "$helper" 2>/dev/null)"; then
    echo "error: iMCP Helper still has get-task-allow after signing." >&2
    exit 1
fi

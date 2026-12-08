#!/bin/bash
# Fork only. Checks a built iMCP.app before it is installed. Exits 1 if:
#   - `codesign --verify --deep --strict` rejects it,
#   - any Mach-O in it has get-task-allow, which lets any process of the user attach a debugger and use
#     the app's or iMCP Helper's permissions,
#   - the app, imcp-server, iMCP Helper, an XPC service or a bundled helper tool lacks the hardened runtime.
# A bundle that carries the dev bootstrap and that other users can read gets a one-line notice, not a failure.
#
# Usage: Scripts/verify-install.sh <path to iMCP.app>
set -euo pipefail

app="${1:?Pass the app to check.}"
app="${app%/}"
[[ -d "$app/Contents" ]] || {
    echo "error: $app isn't an app bundle." >&2
    exit 1
}
repo="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
failed=0

if ! codesign --verify --deep --strict "$app"; then
    echo "error: codesign --verify --deep --strict rejects $app." >&2
    failed=1
fi

is_macho() { grep -q 'Mach-O' <<<"$(/usr/bin/file -b "$1")"; }

# Every Mach-O, wherever it is in the bundle.
machos="$scratch/machos"
: >"$machos"
while IFS= read -r -d '' file; do
    if is_macho "$file"; then printf '%s\n' "$file" >>"$machos"; fi
done < <(find "$app" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) -print0)

while IFS= read -r file; do
    entitlements="$scratch/entitlements.plist"
    codesign -d --entitlements - --xml "$file" >"$entitlements" 2>/dev/null || : >"$entitlements"
    [[ -s "$entitlements" ]] || continue
    for key in get-task-allow com.apple.security.get-task-allow; do
        if [[ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$entitlements" 2>/dev/null)" == true ]]; then
            echo "error: ${file#"$app"/} has $key." >&2
            failed=1
        fi
    done
done <"$machos"

# The executables that run as their own processes need the hardened runtime.
main_code=("$app")
for item in "$app"/Contents/MacOS/* "$app"/Contents/Helpers/* "$app"/Contents/XPCServices/*.xpc; do
    [[ -e "$item" ]] || continue
    [[ "$item" == "$app/Contents/MacOS/"* && ! -f "$item" ]] && continue
    main_code+=("$item")
done
for code in "${main_code[@]}"; do
    if [[ -f "$code" ]] && ! is_macho "$code"; then continue; fi
    if ! grep -q 'flags=.*runtime' <<<"$(codesign -dv "$code" 2>&1)"; then
        echo "error: ${code#"$app"/} doesn't have the hardened runtime." >&2
        failed=1
    fi
done

# The dev bootstrap holds the hub key and device secrets. Only Oliver's own installs carry it.
values="$scratch/values"
if "$repo/Scripts/bootstrap-values.sh" "$repo/Shared/Mobile/GeneratedBootstrapSecrets.swift" "$values" 2>/dev/null \
    && [[ -s "$values" ]]; then
    executable="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
    mode="$(stat -f '%Lp' "$executable")"
    if ((8#$mode & 8#044)) && grep -qF -f "$values" "$executable"; then
        echo "notice: $app carries the dev bootstrap secrets, and its executable is readable by others (mode $mode)."
    fi
fi

if ((failed)); then
    echo "$app failed the install checks." >&2
    exit 1
fi
echo "$app passed the install checks."

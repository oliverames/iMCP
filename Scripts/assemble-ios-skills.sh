#!/bin/bash
# Assembles the iOS Skills bundle for a build, overlaying private engine guidance
# from ../engines when present. The public base skills live in
# iOS/Skills.skillsbundle and are committed; this script copies them to a build
# directory and appends engine overlays, keeping private engine names out of the
# repository (paralleling Scripts/embed-engines.sh for the Mac helper).
#
# Usage: Scripts/assemble-ios-skills.sh [output-dir]
#   output-dir  where to write the assembled Skills.skillsbundle (default: build/)
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$repo/build}"
base="$repo/iOS/Skills.skillsbundle"
engines="${IMCP_ENGINES_DIR:-$repo/../engines}"

rm -rf "$out/Skills.skillsbundle"
mkdir -p "$out"
ditto "$base" "$out/Skills.skillsbundle"

# Overlay private engine guidance into the domain skills when the engines repo
# ships a SKILL.md overlay. Nothing private is committed here; the overlay is
# copied at build time only.
if [[ -d "$engines" ]]; then
    while IFS= read -r -d '' overlay; do
        domain="$(basename "$(dirname "$overlay")")"
        target="$out/Skills.skillsbundle/Skills/$domain/SKILL.md"
        if [[ -f "$target" ]]; then
            printf '\n\n' >>"$target"
            cat "$overlay" >>"$target"
        fi
    done < <(find "$engines" -maxdepth 3 -name 'SKILL.md' -print0 2>/dev/null)
fi

echo "Assembled $out/Skills.skillsbundle"
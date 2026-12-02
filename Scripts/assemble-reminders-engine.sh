#!/bin/bash
# Fork only. Puts the Reminders engine (RemCTL, MIT, https://github.com/viticci/remctl)
# into an engines directory that Scripts/embed-engines.sh copies into iMCP Helper.
#
# Usage: Scripts/assemble-reminders-engine.sh <remctl checkout> <engines directory>
# The engines directory also needs a Python 3.13 runtime in its "python" folder.
set -euo pipefail

source_dir="${1:?Pass the RemCTL checkout.}"
engines="${2:?Pass the engines directory.}"
destination="$engines/reminders"
target="$(uname -m)-apple-macosx14.0"

[[ -f "$source_dir/remctl" && -f "$source_dir/remctl-private.m" ]] \
    || { echo "error: $source_dir isn't a RemCTL checkout." >&2; exit 1; }

rm -rf "$destination"
mkdir -p "$destination/bin"
cp "$source_dir/remctl" "$source_dir"/remctl_*.py "$source_dir"/remctl_*.html "$source_dir/LICENSE" "$destination/"
# The tools are iMCP's Reminders tools, so their text says Reminders, not the engine's product name.
/usr/bin/python3 "$(dirname "$0")/adapt-reminders-engine.py" "$destination"

swiftc -target "$target" -O -framework EventKit -framework Contacts -framework Foundation \
    -o "$destination/bin/remctl-bridge" "$source_dir/remctl-bridge.swift"
clang -target "$target" -fobjc-arc -O -F/System/Library/PrivateFrameworks \
    -framework Foundation -framework AppKit -framework ReminderKit \
    -o "$destination/bin/remctl-private" "$source_dir/remctl-private.m"

# How iMCP Helper runs the engine, what each command may say, and which tools its resources need.
/usr/bin/jq . "$(dirname "$0")/reminders-engine.json" >"$destination/engine.json"

echo "Assembled the Reminders engine in $destination."

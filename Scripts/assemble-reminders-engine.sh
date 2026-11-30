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

swiftc -target "$target" -O -framework EventKit -framework Contacts -framework Foundation \
    -o "$destination/bin/remctl-bridge" "$source_dir/remctl-bridge.swift"
clang -target "$target" -fobjc-arc -O -F/System/Library/PrivateFrameworks \
    -framework Foundation -framework AppKit -framework ReminderKit \
    -o "$destination/bin/remctl-private" "$source_dir/remctl-private.m"

/usr/bin/jq -n '
  {
    id: "reminders",
    prefix: "remctl_",
    executable: "${ENGINES}/python/bin/python3",
    arguments: ["-B", "-s", "${ENGINES}/reminders/remctl", "mcp"],
    environment: {
      PYTHONDONTWRITEBYTECODE: "1",
      PYTHONNOUSERSITE: "1",
      REMCTL_CAPABILITY_HOST: "direct",
      REMCTL_SKIP_ONBOARD: "1",
      REMCTL_BRIDGE_PATH: "${ENGINES}/reminders/bin/remctl-bridge",
      REMCTL_PRIVATE_PATH: "${ENGINES}/reminders/bin/remctl-private"
    }
  }
' >"$destination/engine.json"

echo "Assembled the Reminders engine in $destination."

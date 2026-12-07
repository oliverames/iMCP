#!/bin/zsh
# Home Server only: starts iMCP Helper and writes its privacy grants, for a Mac where
# SIP and AMFI are off, so macOS neither registers third-party background items nor
# shows their consent prompts. Run it by hand from a Terminal with Full Disk Access:
#
#   zsh ~/imcp-helper-setup.sh   (copy of Scripts/home-server-helper-setup.sh)           # load the helper and write its grants
#   zsh ~/imcp-helper-setup.sh   (copy of Scripts/home-server-helper-setup.sh) --check   # list the helper's grants only
#
# Same procedure as ~/grant_tcc_permissions.sh. Run it again after an iMCP install that
# changes the helper's signature; it replaces its own rows.
set -euo pipefail

SQLITE=/usr/bin/sqlite3
APP=/Applications/iMCP.app
HELPER="$APP/Contents/Helpers/iMCP Helper.app"
LABEL=com.amesconsulting.imcp.mac.home-helper
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
[[ -d "$HELPER" ]] || { echo "Not installed: $HELPER" >&2; exit 1; }
CLIENT=$(defaults read "$HELPER/Contents/Info" CFBundleIdentifier)

USER_DB="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
if [[ ! -e "$USER_DB" ]]; then
    tccd_pid=$(pgrep -u "$USER" -f 'TCC.framework/Support/tccd$' | head -1)
    USER_DB=$(lsof -p "$tccd_pid" -Fn 2>/dev/null | sed -n 's/^n//p' | grep '/com.apple.TCC/TCC.db$' | head -1)
    [[ -n "$USER_DB" ]] || { echo "Could not find this user's TCC database." >&2; exit 1; }
fi
USER_SUDO=""
if ! $SQLITE -readonly "$USER_DB" "SELECT count(*) FROM access;" >/dev/null 2>&1; then
    echo "Reading $USER_DB needs sudo."
    USER_SUDO=sudo
fi

check() {
    echo "== $CLIENT in $USER_DB"
    $USER_SUDO $SQLITE -readonly "$USER_DB" \
        "SELECT service, indirect_object_identifier, auth_value FROM access WHERE client = '$CLIENT' ORDER BY service;"
    echo "== launchd"
    launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | grep -E '^\s*(state|program|path) =' || echo "$LABEL is not loaded"
}
if [[ "${1:-}" == "--check" ]]; then check; exit 0; fi
[[ "$(csrutil status)" == *disabled* ]] || { echo "SIP is enabled; use Login Items and the normal prompts instead." >&2; exit 1; }

# 1. The launch agent, loaded by hand because macOS won't register it here.
#    The same label and Mach service as the copy inside iMCP, with an absolute path.
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>Program</key><string>$HELPER/Contents/MacOS/iMCP Helper</string>
    <key>MachServices</key><dict><key>com.amesconsulting.imcp.mac.home-xpc</key><true/></dict>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
    <key>RunAtLoad</key><false/>
</dict>
</plist>
PLIST_END
plutil -lint "$PLIST" >/dev/null
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Loaded $LABEL"

# 2. Privacy grants, written directly because tccd won't prompt here.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
requirement_hex() {
    local requirement
    requirement=$(codesign -d -r- "$1" 2>&1 | sed -n 's/^#* *designated => //p')
    [[ -n "$requirement" ]] || { echo "No designated requirement for $1" >&2; exit 1; }
    printf '%s' "$requirement" | csreq -r- -b "$WORK/req"
    xxd -p "$WORK/req" | tr -d '\n'
}
CLIENT_REQ=$(requirement_hex "$HELPER")
grant() {
    local service="$1" target_id="${2:-UNUSED}" target_req="${3:-}"
    local columns="service, client, client_type, auth_value, auth_reason, auth_version, csreq, indirect_object_identifier, flags, last_modified"
    local values="'$service', '$CLIENT', 0, 2, 2, 1, X'$CLIENT_REQ', '$target_id', 0, CAST(strftime('%s','now') AS INTEGER)"
    if [[ -n "$target_req" ]]; then
        columns+=", indirect_object_identifier_type, indirect_object_code_identity"
        values+=", 0, X'$target_req'"
    fi
    $USER_SUDO $SQLITE "$USER_DB" "INSERT OR REPLACE INTO access ($columns) VALUES ($values);"
    echo "granted $service ${target_id/UNUSED/}"
}
apple_events() {
    local target target_id target_req
    for target in "$@"; do
        target_id=$(defaults read "$target/Contents/Info" CFBundleIdentifier)
        target_req=$(requirement_hex "$target")
        grant kTCCServiceAppleEvents "$target_id" "$target_req"
    done
}

stamp=$(date +%Y%m%d-%H%M%S)
$USER_SUDO cp "$USER_DB" "$HOME/TCC-user-$stamp.db.bak"
echo "User database backed up to ~/TCC-user-$stamp.db.bak"
grant kTCCServiceReminders
grant kTCCServiceSpeechRecognition
grant kTCCServiceWillow
apple_events /System/Applications/Notes.app /System/Applications/Reminders.app /System/Applications/Mail.app

if [[ -n "$USER_SUDO" ]]; then
    owner=$(sudo stat -f '%Su:%Sg' "$USER_DB")
    sudo $SQLITE "$USER_DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null
    for f in "$USER_DB" "$USER_DB-wal" "$USER_DB-shm"; do [[ -e "$f" ]] && sudo chown "$owner" "$f"; done
fi
killall tccd 2>/dev/null || true

# 3. Restart iMCP so it connects to the helper.
osascript -e 'quit app id "com.amesconsulting.imcp.mac"' >/dev/null 2>&1 || true
for i in {1..20}; do pgrep -f "$APP/Contents/MacOS/iMCP" >/dev/null || break; sleep 1; done
open -a "$APP"
echo "Done. iMCP was reopened; Settings → iMCP Helper should show it on."
check

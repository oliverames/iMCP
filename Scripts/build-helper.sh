#!/bin/bash
# Xcode cannot select a Catalyst variant for a native macOS target dependency.
set -euo pipefail

: "${SRCROOT:?Run this script from the iMCP Xcode build phase.}"
: "${TARGET_BUILD_DIR:?Missing Xcode product directory.}"
: "${WRAPPER_NAME:?Missing Xcode app wrapper name.}"
: "${CONFIGURATION:?Missing Xcode configuration.}"
: "${PROJECT_TEMP_DIR:?Missing Xcode intermediates directory.}"

# A build that sets EMBED_HOME_HELPER=NO leaves the helper out.
if [[ "${EMBED_HOME_HELPER:-YES}" != YES ]]; then
    echo "Skipping iMCP Helper (EMBED_HOME_HELPER=${EMBED_HOME_HELPER})."
    # Remove a helper left by an earlier build in the same directory.
    rm -rf "$TARGET_BUILD_DIR/$WRAPPER_NAME/Contents/Helpers/iMCP Helper.app"
    rm -rf "$TARGET_BUILD_DIR/$WRAPPER_NAME/Contents/Library/LoginItems/iMCP Helper.app"
    rm -f "$TARGET_BUILD_DIR/$WRAPPER_NAME/Contents/Library/LaunchAgents/$PRODUCT_BUNDLE_IDENTIFIER.home-helper.plist"
    exit 0
fi

helper_derived_data="$PROJECT_TEMP_DIR/HelperDerivedData"
helper_signing="${HELPER_CODE_SIGNING_ALLOWED:-YES}"

xcodebuild_args=(
    -quiet
    -project "$SRCROOT/iMCP.xcodeproj"
    -scheme "iMCP Helper"
    -configuration "$CONFIGURATION"
    -destination 'platform=macOS,variant=Mac Catalyst'
    -derivedDataPath "$helper_derived_data"
)
if [[ "$helper_signing" == YES ]]; then
    xcodebuild_args+=(-allowProvisioningUpdates)
fi
# A build of iMCP with its own bundle identifier names its helper after it
# (HomeHelperIdentity finds the app from the helper's identifier), so pass the choice through.
if [[ -n "${HELPER_BUNDLE_IDENTIFIER:-}" ]]; then
    xcodebuild_args+=(HELPER_BUNDLE_IDENTIFIER="$HELPER_BUNDLE_IDENTIFIER")
fi
# Developer ID profiles can't carry the HomeKit entitlement, so a public build
# (HELPER_HOMEKIT=NO) signs the helper without it and leaves Home out of the helper's code.
if [[ "${HELPER_HOMEKIT:-YES}" == NO ]]; then
    xcodebuild_args+=(
        CODE_SIGN_ENTITLEMENTS=Helper/HelperPublic.entitlements
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) NO_HOMEKIT'
    )
fi
xcodebuild_args+=(
    CODE_SIGNING_ALLOWED="$helper_signing"
    CODE_SIGNING_REQUIRED="$helper_signing"
    build
)

# Keep the nested build's environment, products, and build database separate.
# Inherited Xcode settings otherwise rename package products after the native app.
env -i PATH="$PATH" HOME="$HOME" USER="$USER" LOGNAME="$LOGNAME" \
    TMPDIR="${TMPDIR:-/tmp}" DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}" \
    xcodebuild "${xcodebuild_args[@]}"

helper_product="$helper_derived_data/Build/Products/$CONFIGURATION-maccatalyst/iMCP Helper.app"
helper_destination="$TARGET_BUILD_DIR/$WRAPPER_NAME/Contents/Helpers/iMCP Helper.app"
if [[ ! -d "$helper_product/Contents/MacOS" ]]; then
    echo 'error: The iMCP Helper build did not produce a Catalyst app.' >&2
    exit 1
fi
mkdir -p "$(dirname "$helper_destination")"
# ditto preserves the helper's development signature when the native Debug app is unsigned.
# Remove stale files if the nested app's contents changed between builds.
rm -rf "$helper_destination"
ditto "$helper_product" "$helper_destination"

# Remove any stale bundled engines directory left from older builds.
rm -rf "$helper_destination/Contents/Resources/Engines"

# Re-sign the Catalyst helper in Release without get-task-allow.
# Xcode signs the Catalyst helper with get-task-allow: the development profile adds get-task-allow and
# BaseEntitlements-maccatalyst.plist adds com.apple.security.get-task-allow. That base file also supplies
# application-identifier, which HomeKit's profile check needs, so CODE_SIGN_INJECT_BASE_ENTITLEMENTS stays on
# for the helper and a Release build removes the two keys here instead. Then no process can attach a debugger
# to the helper and use its permissions. Debug builds keep them.
if [[ "$helper_signing" == YES && "${CODE_SIGNING_ALLOWED:-NO}" == YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
    signing_identity="${EXPANDED_CODE_SIGN_IDENTITY}"
    entitlements_args=("--preserve-metadata=identifier,entitlements,flags")
    helper_entitlements=""
    if [[ "${CONFIGURATION:-}" == Release ]]; then
        helper_entitlements="$(mktemp)"
        trap 'rm -f "$helper_entitlements"' EXIT
        codesign -d --entitlements - --xml "$helper_destination" 2>/dev/null >"$helper_entitlements"
        plutil -lint "$helper_entitlements" >/dev/null
        for key in get-task-allow com.apple.security.get-task-allow; do
            # PlistBuddy, because plutil reads the dots in a key as a path.
            /usr/libexec/PlistBuddy -c "Delete :$key" "$helper_entitlements" >/dev/null 2>&1 || true
        done
        entitlements_args=("--preserve-metadata=identifier,flags" --entitlements "$helper_entitlements")
    fi
    codesign --force --sign "$signing_identity" --timestamp=none "${entitlements_args[@]}" "$helper_destination"
    codesign --verify --strict "$helper_destination"
    if [[ "${CONFIGURATION:-}" == Release ]] \
        && grep -q 'get-task-allow' <<<"$(codesign -d --entitlements - --xml "$helper_destination" 2>/dev/null)"; then
        echo "error: iMCP Helper still has get-task-allow after signing." >&2
        exit 1
    fi
fi

# Write the launch agent that iMCP registers with SMAppService.
# Its names derive from iMCP's bundle identifier, as HomeHelperIdentity does.
agent_dir="$TARGET_BUILD_DIR/$WRAPPER_NAME/Contents/Library/LaunchAgents"
mkdir -p "$agent_dir"
sed "s/__APP_BUNDLE_IDENTIFIER__/$PRODUCT_BUNDLE_IDENTIFIER/g" \
    "$SRCROOT/Scripts/home-helper.launchd.plist.in" \
    >"$agent_dir/$PRODUCT_BUNDLE_IDENTIFIER.home-helper.plist"
plutil -lint "$agent_dir/$PRODUCT_BUNDLE_IDENTIFIER.home-helper.plist"

# Bundle cloudflared inside Contents/Helpers with sandbox-inherit entitlements when installed locally,
# so the sandboxed Mac app can run Cloudflare Tunnel without reading outside its container.
cloudflared_src=""
for candidate in /opt/homebrew/bin/cloudflared /usr/local/bin/cloudflared /opt/local/bin/cloudflared; do
    if [[ -x "$candidate" ]]; then
        cloudflared_src="$candidate"
        break
    fi
done
cloudflared_dst="$TARGET_BUILD_DIR/$WRAPPER_NAME/Contents/Helpers/cloudflared"
# The bundled cloudflared is pinned by version and SHA-256 (engines#14): a Homebrew update must not
# silently change what ships. Bump both values together when updating cloudflared.
CLOUDFLARED_VERSION="2026.12.0"
CLOUDFLARED_SHA256="2a2a24098e316b181272f3e4fa818671afb798c3861da3d27c01381934cdae5a"
if [[ -n "$cloudflared_src" ]]; then
    actual_version="$("$cloudflared_src" --version 2>/dev/null | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
    actual_sha256="$(shasum -a 256 "$cloudflared_src" | awk '{print $1}')"
    if [[ "$actual_version" != "$CLOUDFLARED_VERSION" || "$actual_sha256" != "$CLOUDFLARED_SHA256" ]]; then
        echo "error: $cloudflared_src is cloudflared $actual_version (sha256 $actual_sha256), not the pinned $CLOUDFLARED_VERSION ($CLOUDFLARED_SHA256)." >&2
        echo "Update CLOUDFLARED_VERSION and CLOUDFLARED_SHA256 in Scripts/build-helper.sh together, or install the pinned version." >&2
        exit 1
    fi
    cp -fL "$cloudflared_src" "$cloudflared_dst"
    chmod 755 "$cloudflared_dst"
    if [[ "${CODE_SIGNING_ALLOWED:-NO}" == YES ]] && [[ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
        codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" -o runtime --timestamp=none \
            --entitlements "$SRCROOT/Scripts/Cloudflared.entitlements" \
            "$cloudflared_dst"
    fi
else
    rm -f "$cloudflared_dst"
fi

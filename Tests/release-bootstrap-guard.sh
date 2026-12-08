#!/bin/bash
# The release archive is built without the dev bootstrap, the developer's own secrets file comes back
# whether the build succeeds or fails, and an app that carries a secret value is refused.
set -euo pipefail

scripts="$(cd "$(dirname "$0")/../Scripts" && pwd)"
fixture_dir="$(mktemp -d)"
trap 'rm -rf "${fixture_dir}"' EXIT
cd "${fixture_dir}"
mkdir -p Scripts Shared/Mobile bin
cp "${scripts}/release.sh" "${scripts}/generate-bootstrap-secrets.sh" "${scripts}/bootstrap-values.sh" Scripts/

secrets=Shared/Mobile/GeneratedBootstrapSecrets.swift
cat > "${secrets}" <<'EOF'
enum DevBootstrapSecrets {
    static let isConfigured: Bool = true
    static let mobileDeviceKeyBase64: String = "fixture-device-key-0123456789"
    static let cloudflareTunnelToken: String = "fixture-tunnel-token-9876543210"
}
EOF
chmod 600 "${secrets}"
cp -p "${secrets}" original.swift

# Stands in for xcodebuild: it records what the build saw and leaves a built app behind.
cat > bin/xcodebuild <<'EOF'
#!/bin/bash
set -eu
printf '%s\n' "$@" > xcodebuild-arguments
cp Shared/Mobile/GeneratedBootstrapSecrets.swift secrets-during-build
printf '%s\n' "${IMCP_ENGINES_DIR:-}" > engines-during-build
[[ -z "${FAIL_BUILD:-}" ]] || exit 65
mkdir -p dist/export/iMCP.app/Contents/MacOS
cp /usr/bin/true dist/export/iMCP.app/Contents/MacOS/iMCP
EOF
chmod +x bin/xcodebuild

run_release() {
  env -i PATH="${fixture_dir}/bin:/usr/bin:/bin" HOME="${fixture_dir}" FAIL_BUILD="${FAIL_BUILD:-}" \
    APP_BUNDLE=dist/export/iMCP.app /bin/bash Scripts/release.sh "$1"
}

run_release archive
grep -q 'isConfigured: Bool = false' secrets-during-build
# shellcheck disable=SC2016 # the literal argument xcodebuild receives
grep -qx 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) IMCP_OMIT_BOOTSTRAP' xcodebuild-arguments
[[ -s engines-during-build && ! -e "$(cat engines-during-build)/notes" ]]
cmp original.swift "${secrets}"
[[ "$(stat -f '%Lp' "${secrets}")" == 600 ]]

# A failed build restores the secrets file too.
if FAIL_BUILD=1 run_release archive; then
  echo "The failed build reported success." >&2
  exit 1
fi
cmp original.swift "${secrets}"

# The built app has no secret values, so it passes; one that carries a value is refused.
run_release verify-public
printf 'fixture-tunnel-token-9876543210' >> dist/export/iMCP.app/Contents/MacOS/iMCP
if run_release verify-public 2> refusal; then
  echo "An app with a dev bootstrap value passed." >&2
  exit 1
fi
grep -q 'contains a dev bootstrap value' refusal
if grep -q 'fixture-tunnel-token' refusal; then
  echo "The refusal printed a secret value." >&2
  exit 1
fi
echo "Release bootstrap guard holds."

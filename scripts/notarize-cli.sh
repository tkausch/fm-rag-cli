#!/bin/sh
# Builds the fm-rag command-line tool, signs it with a Developer ID certificate, has Apple
# notarize it and writes a zip you can hand to users: Gatekeeper opens it without a warning.
#
#   dist-notarized/fm-rag-<version>-macos-arm64.zip       fm-rag, README and LICENSE
#   dist-notarized/fm-rag-<version>-macos-arm64.zip.sha256
#
# One-time setup on this Mac:
#   1. Get a "Developer ID Application" certificate (Xcode > Settings > Accounts >
#      Manage Certificates > + > Developer ID Application). Only the Account Holder can.
#   2. Store notarization credentials in the keychain, with an app-specific password from
#      appleid.apple.com (or use --key/--key-id/--issuer with an App Store Connect API key):
#        xcrun notarytool store-credentials fm-rag-notary \
#            --apple-id <your Apple ID> --team-id <TEAMID> --password <app-specific password>
#
# Usage: scripts/notarize-cli.sh <version>
# Environment:
#   SIGN_IDENTITY   certificate name or SHA-1; default: the first "Developer ID Application"
#   NOTARY_PROFILE  notarytool keychain profile; default: fm-rag-notary
#
# The Private Cloud Compute entitlement is left out on purpose. It is a restricted
# entitlement that needs a provisioning profile, which a bare command-line binary can't
# carry; signing with it makes macOS refuse to launch the tool. So this build supports the
# on-device model only. The zip can't be stapled (only .app, .dmg and .pkg can); Gatekeeper
# checks the notarization ticket online on first launch.
set -eu

version="${1:?usage: scripts/notarize-cli.sh <version>}"
profile="${NOTARY_PROFILE:-fm-rag-notary}"
cd "$(dirname "$0")/.."

identity="${SIGN_IDENTITY:-}"
if [ -z "$identity" ]; then
    identity="$(security find-identity -v -p codesigning \
        | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' | head -n 1)"
fi
if [ -z "$identity" ]; then
    echo "error: no 'Developer ID Application' certificate in the keychain." >&2
    echo "       Create one in Xcode (Settings > Accounts > Manage Certificates)." >&2
    exit 1
fi
if ! xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
    echo "error: notarytool profile '$profile' not found or not valid." >&2
    echo "       Run: xcrun notarytool store-credentials $profile --apple-id ... --team-id ..." >&2
    exit 1
fi
echo "Signing as: $identity"

swift build -c release --arch arm64 --product fm-rag
bin="$(swift build -c release --arch arm64 --show-bin-path)"

out="dist-notarized"
name="fm-rag-${version}-macos-arm64"
rm -rf "$out"
mkdir -p "$out/$name"
cp "$bin/fm-rag" README.md LICENSE "$out/$name/"

# Hardened runtime and a secure timestamp are required for notarization.
codesign --force --options runtime --timestamp --sign "$identity" "$out/$name/fm-rag"
codesign --verify --strict --verbose=2 "$out/$name/fm-rag"

# Submit a zip and wait for Apple's verdict; notarytool exits non-zero if it is rejected.
ditto -c -k --keepParent "$out/$name" "$out/$name.zip"
if ! xcrun notarytool submit "$out/$name.zip" --keychain-profile "$profile" --wait \
        | tee "$out/notary.log"; then
    echo "error: notarization failed; see $out/notary.log" >&2
    exit 1
fi
if ! grep -q "status: Accepted" "$out/notary.log"; then
    id="$(sed -n 's/^ *id: //p' "$out/notary.log" | head -n 1)"
    echo "error: Apple did not accept the submission. Details:" >&2
    echo "       xcrun notarytool log $id --keychain-profile $profile" >&2
    exit 1
fi

# Gatekeeper's verdict for a bare binary is only meaningful after a quarantine download, so
# check the signature and notarization ticket directly.
spctl --assess --type execute --verbose=2 "$out/$name/fm-rag" || true

cd "$out"
shasum -a 256 "$name.zip" > "$name.zip.sha256"
ls -l "$name.zip" "$name.zip.sha256"
echo "Done. Distribute $out/$name.zip"

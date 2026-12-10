#!/bin/sh
# Builds the release files for Apple silicon into dist/:
#
#   fm-rag-<version>-macos-arm64.tar.gz      the command-line tool, README and LICENSE
#   FMRagApp-<version>-macos-arm64.zip       FMRagApp.app, with the command-line tool inside
#   *.sha256                                 a checksum for each
#
# Both are ad-hoc signed (no Apple account): Gatekeeper warns on first open, and the
# Private Cloud Compute entitlement is not included, so only the on-device model works.
#
# Usage: scripts/package-release.sh <version>
# Needs Xcode's toolchain (the app uses SwiftUI macros); set DEVELOPER_DIR if needed.
set -eu

version="${1:?usage: scripts/package-release.sh <version>}"
cd "$(dirname "$0")/.."

swift build -c release --arch arm64 --product fm-rag
swift build -c release --arch arm64 --product FMRagApp
bin="$(swift build -c release --arch arm64 --show-bin-path)"

rm -rf dist
mkdir -p dist

# Command-line tool.
cli="fm-rag-${version}-macos-arm64"
mkdir "dist/$cli"
cp "$bin/fm-rag" README.md LICENSE "dist/$cli/"
codesign --force --sign - "dist/$cli/fm-rag"
tar -C dist -czf "dist/$cli.tar.gz" "$cli"

# App bundle. The command-line tool sits next to the app's executable, so it can be linked
# into the PATH from the installed app.
app="dist/FMRagApp.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/FMRagApp" "$bin/fm-rag" "$app/Contents/MacOS/"
cp Support/AppIcon.icns "$app/Contents/Resources/"   # rebuilt by scripts/make-icon.sh
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>li.kausch.fm-rag</string>
    <key>CFBundleName</key>
    <string>FMRagApp</string>
    <key>CFBundleExecutable</key>
    <string>FMRagApp</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${version}</string>
    <key>CFBundleVersion</key>
    <string>${version}</string>
    <key>LSMinimumSystemVersion</key>
    <string>27.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF
# Sign the nested tool first, then the bundle (codesign --deep is deprecated).
codesign --force --sign - "$app/Contents/MacOS/fm-rag"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "dist/FMRagApp-${version}-macos-arm64.zip"

cd dist
for f in *.tar.gz *.zip; do shasum -a 256 "$f" > "$f.sha256"; done
ls -l

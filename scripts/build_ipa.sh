#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

rm -rf build/
mkdir -p build

VERSION=$(awk '/MARKETING_VERSION = / { sub(/^.*MARKETING_VERSION = /, ""); sub(/;.*$/, ""); print; exit }' lara.xcodeproj/project.pbxproj)
BUILD_NUMBER=$(awk '/CURRENT_PROJECT_VERSION = / { sub(/^.*CURRENT_PROJECT_VERSION = /, ""); sub(/;.*$/, ""); print; exit }' lara.xcodeproj/project.pbxproj)
if [ -z "${VERSION}" ] || [ -z "${BUILD_NUMBER}" ]; then
  echo "Failed to read MARKETING_VERSION/CURRENT_PROJECT_VERSION from lara.xcodeproj/project.pbxproj" >&2
  exit 1
fi

# Keep Debug as the shipping default: #if DEBUG gates UI/compatibility behavior
# and Release optimization has not been validated for the kernel/decrypt paths.
CONFIGURATION="${CONFIGURATION:-Debug}"
case "$CONFIGURATION" in
  Debug|Release) ;;
  *)
    echo "Unsupported CONFIGURATION: ${CONFIGURATION} (expected Debug or Release)" >&2
    exit 1
    ;;
esac

echo "Build Started!"
echo "Version: ${VERSION} (${BUILD_NUMBER})"
echo "Configuration: ${CONFIGURATION}"
echo

xcodebuild \
  -project lara.xcodeproj \
  -scheme lara \
  -configuration "$CONFIGURATION" \
  -sdk iphoneos \
  -arch arm64e \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="Config/lara.entitlements" \
  archive \
  -archivePath "$PWD/build/lara.xcarchive" 2>&1 | tee build/xcodebuild.log

APP_PATH="$PWD/build/lara.xcarchive/Products/Applications/lara.app"
if [ ! -d "$APP_PATH" ]; then
  echo "Missing app at $APP_PATH"
  exit 1
fi
rm -rf "$PWD/build/Payload"
mkdir -p "$PWD/build/Payload"
cp -R "$APP_PATH" "$PWD/build/Payload/"

plutil -replace UIFileSharingEnabled -bool YES "$PWD/build/Payload/lara.app/Info.plist"

if command -v ldid >/dev/null 2>&1; then
  ldid -SConfig/lara.entitlements "$PWD/build/Payload/lara.app/lara"
else
  codesign --force --sign - --entitlements Config/lara.entitlements \
    "$PWD/build/Payload/lara.app/lara"
fi
(cd "$PWD/build" && /usr/bin/zip -qry lara.ipa Payload)
(cd "$PWD/build" && /usr/bin/shasum -a 256 lara.ipa > lara.ipa.sha256)
(cd "$PWD/build" && /usr/bin/shasum -a 256 -c lara.ipa.sha256)
printf '%s (%s)\n' "${VERSION}" "${BUILD_NUMBER}" > "$PWD/build/version.txt"

echo
echo "build successful!"
echo "ipa at: build/lara.ipa"
cat "$PWD/build/lara.ipa.sha256"
exit 0

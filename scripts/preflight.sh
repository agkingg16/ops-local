#!/bin/bash
# Verify local tools without installing anything, querying providers or signing in.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo 'Use an Apple Silicon Mac.' >&2; exit 1; }
minimum=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' Info.plist)
version=$(sw_vers -productVersion)
(( ${version%%.*} >= ${minimum%%.*} )) || { echo "Requires macOS $minimum or newer." >&2; exit 1; }
for tool in xcrun codesign otool lipo iconutil ditto shasum plutil; do
    command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }
done
for tool in swiftc clang; do
    xcrun --sdk macosx --find "$tool" >/dev/null
done
sdk=$(xcrun --sdk macosx --show-sdk-version)
(( ${sdk%%.*} >= ${minimum%%.*} )) || { echo 'Select a current Xcode macOS SDK.' >&2; exit 1; }
plutil -lint Info.plist
echo "Apple Silicon, macOS $version, SDK $sdk, compiler and packaging tools available."

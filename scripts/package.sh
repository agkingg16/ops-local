#!/bin/bash
# Standalone build. No package manager, external network or database required.
set -euo pipefail
bundle_only=false
if [[ $# == 1 && ${1:-} == --app-bundle ]]; then
    bundle_only=true
    exec 3>&1 1>&2
elif (( $# )); then
    echo 'Usage: package.sh [--app-bundle]' >&2
    exit 2
fi
cd "$(dirname "$0")/.."
umask 077
scripts/preflight.sh
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
mkdir -p .build
if ! "$bundle_only"; then
    mkdir -p dist
fi
work=$(mktemp -d "$PWD/.build/package.XXXXXXXX")
app="$work/Ops Local.app"
bin="$app/Contents/MacOS"
resources="$app/Contents/Resources"
mkdir -p "$bin" "$resources" "$work/OpsLocal.iconset"
cache="$PWD/.build/modules"
target=arm64-apple-macos14.0
cp Info.plist "$app/Contents/"
cp LICENSE AI_SETUP.md CLAUDE_CODE.md PRIVACY.md NOTICE.md "$resources/"
xcrun swiftc -module-cache-path "$cache" scripts/Icon.swift -o "$work/icon"
"$work/icon" "$work/OpsLocal.iconset"
iconutil -c icns "$work/OpsLocal.iconset" -o "$resources/OpsLocal.icns"
xcrun clang -target "$target" -Wall -Wextra -Werror -Os -fmodules-cache-path="$cache" \
  -ffile-prefix-map="$PWD"=. Sensors/main.c -framework IOKit -framework CoreFoundation -o "$bin/ops-sensors"
xcrun swiftc -target "$target" -swift-version 5 -O -whole-module-optimization \
  -module-cache-path "$cache" -file-prefix-map "$PWD"=. -debug-prefix-map "$PWD"=. \
  Sources/*.swift -lsqlite3 -o "$bin/OpsLocal"
identity="${OPS_SIGN_IDENTITY:--}"
opts=(--force --sign "$identity" --options runtime)
variant=local
if [[ "$identity" != "-" ]]; then
  opts+=(--timestamp)
  variant=signed
else
  opts+=(--timestamp=none)
fi
codesign "${opts[@]}" "$bin/ops-sensors"
codesign "${opts[@]}" "$app"
codesign --verify --deep --strict "$app"
scripts/audit.sh "$app"
if "$bundle_only"; then
    printf '%s\n' "$app" >&3
    exit 0
fi
archive="Ops-Local-$version-arm64-$variant.zip"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$work/$archive"
(cd "$work" && shasum -a 256 "$archive" > "$archive.sha256")
[[ ! -L dist ]]
for file in "$archive" "$archive.sha256"; do
    if [[ -L "dist/$file" ]] || { [[ -e "dist/$file" ]] && ! cmp -s "$work/$file" "dist/$file"; }; then
        echo "A different dist/$file exists. Candidate retained in $work." >&2
        exit 1
    fi
done
for file in "$archive" "$archive.sha256"; do
    if ! (cd dist && ln "$work/$file" . 2>/dev/null); then
        [[ -f "dist/$file" && ! -L "dist/$file" ]] && cmp -s "$work/$file" "dist/$file" || {
            echo "Could not publish dist/$file. Candidate retained in $work." >&2
            exit 1
        }
    fi
done
echo "Built dist/$archive"
if [[ "$variant" == local ]]; then
  echo 'Local preview only. Build from source on another Mac or sign and notarize before distribution.'
fi

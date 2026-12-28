#!/bin/bash
# Package an already stapled Ops Local.app. This never signs, submits or publishes.
set -euo pipefail
umask 077
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
fail() { echo "$*" >&2; exit 1; }
[[ $# == 1 ]] || fail 'Usage: scripts/finalize-release.sh "/path/to/Ops Local.app"'
app=${1%/}
[[ $app == /* ]] || app="$PWD/$app"
[[ ${app##*/} == 'Ops Local.app' && -d "$app" && ! -L "$app" ]] ||
    fail 'Choose a pre-existing, unlinked Ops Local.app bundle.'
cd "$(dirname "$0")/.."
audit="$PWD/scripts/audit.sh"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
[[ $version =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ && $build =~ ^[0-9]+$ ]] ||
    fail 'Invalid checkout version or build.'
verify_bundle() {
    local info="$1/Contents/Info.plist"
    [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info") == "$version" &&
       $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info") == "$build" ]] ||
        fail 'The bundle version or build does not match this checkout.'
    "$audit" --stapled "$1"
    # Check the embedded ticket itself as well as the code requirement.
    xcrun stapler validate "$1"
}

archive="Ops-Local-$version-arm64.zip"
checksum="$archive.sha256"
[[ ! -L dist ]] || fail 'Refusing a linked dist directory.'
for file in "$archive" "$checksum"; do
    [[ ! -e "dist/$file" && ! -L "dist/$file" ]] || fail "Refusing to replace dist/$file."
done
verify_bundle "$app"
mkdir -p dist
cd -P dist
work=$(mktemp -d "$PWD/.finalize.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/unpacked"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$work/$archive"
ditto -x -k "$work/$archive" "$work/unpacked"
copy="$work/unpacked/Ops Local.app"
verify_bundle "$copy"
diff -qr "$app" "$copy" || fail 'The extracted bundle differs from the input.'
(
    cd "$work"
    shasum -a 256 "$archive" > "$checksum"
    shasum -a 256 -c "$checksum"
)
# link(2) fails on every existing destination, including directories and
# dangling symlinks. Expose the ZIP only after the checksum is in place.
/bin/link "$work/$checksum" "$checksum"
if ! /bin/link "$work/$archive" "$archive"; then
    if [[ ! -L "$checksum" && "$checksum" -ef "$work/$checksum" ]]; then unlink "$checksum"; fi
    fail 'Could not create the release ZIP without replacing another file.'
fi
echo "Finalized dist/$archive and dist/$checksum. Verify Gatekeeper on a fresh Mac before release."

#!/bin/bash
# Install or explicitly upgrade a verified standalone app for this user.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

fail() {
    echo "$1" >&2
    exit 1
}

usage='Usage: scripts/install-local.sh [--upgrade] [--no-open]'
if [[ $# == 1 && $1 == --help ]]; then
    printf '%s\n' "$usage"
    exit 0
fi

open_app=true
upgrade=false
for option in "$@"; do
    case "$option" in
        --no-open) open_app=false ;;
        --upgrade) upgrade=true ;;
        *) fail "$usage" ;;
    esac
done

verify_bundle() {
    local bundle=$1 info="$1/Contents/Info.plist"
    [[ -d "$bundle" && ! -L "$bundle" && -f "$info" && ! -L "$info" ]] &&
        [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info") == local.opslocal.monitor &&
           $(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info") == OpsLocal &&
           $(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$info") == APPL ]] &&
        /usr/bin/codesign --verify --deep --strict --test-requirement '=identifier "local.opslocal.monitor"' "$bundle" &&
        /usr/bin/codesign --verify --strict "$bundle/Contents/MacOS/ops-sensors"
}

[[ ${HOME:-} == /* && -d $HOME ]] || fail 'An absolute user home directory is required.'
applications="$HOME/Applications"
target="$applications/Ops Local.app"
[[ ! -L "$applications" && ( ! -e "$applications" || -d "$applications" ) ]] ||
    fail 'The user Applications path is a link or is not a directory. It was left untouched.'

bundle_version() {
    local version
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$1") || return 1
    [[ $version =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ ]] || return 1
    printf '%s\n' "$version"
}

version_number() {
    local major minor patch
    IFS=. read -r major minor patch <<< "$1"
    printf '%d\n' "$((major * 1000000000000 + minor * 1000000 + patch))"
}

app_is_closed() {
    local result
    if /usr/bin/pgrep -x -u "$(/usr/bin/id -u)" OpsLocal >/dev/null; then
        return 1
    else
        result=$?
        [[ $result == 1 ]] && return 0
    fi
    return 2
}

require_closed() {
    if app_is_closed; then return; fi
    fail 'Quit all Ops Local instances before upgrading. The installed app was left in place.'
}

source_version=$(bundle_version Info.plist) || fail 'Invalid source version.'
installed_identity=
if [[ -e "$target" || -L "$target" ]]; then
    verify_bundle "$target" 2>/dev/null ||
        fail 'The install path is occupied by an unverified app, link or file. It was left untouched.'
    installed_version=$(bundle_version "$target/Contents/Info.plist") || fail 'Invalid installed version. The installed app was left in place.'
    if [[ $installed_version == "$source_version" ]]; then
        printf 'Ops Local %s is already installed at %s.\n' "$installed_version" "$target"
        exit 0
    fi
    (( $(version_number "$source_version") > $(version_number "$installed_version") )) ||
        fail "Ops Local $installed_version is newer than source version $source_version. The installed app was left in place."
    $upgrade || fail "Ops Local $installed_version is installed. To replace it with $source_version, rerun with --upgrade."
    require_closed
    if /usr/bin/codesign --verify --strict --test-requirement \
        '=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' \
        "$target" 2>/dev/null; then
        echo 'Warning: this upgrade replaces a Developer ID app with an ad hoc local build. The new app cannot verify updates against the original signing team.' >&2
    fi
    installed_identity=$(/usr/bin/stat -f '%d:%i' "$target")
elif $upgrade; then
    fail 'No installed Ops Local was found at the upgrade path. Run without --upgrade for a fresh install.'
fi

candidate=$(OPS_SIGN_IDENTITY=- scripts/package.sh --app-bundle)
[[ "$candidate" == /*/Ops\ Local.app && "$candidate" != *$'\n'* ]] ||
    fail 'The build did not return one absolute Ops Local bundle path.'
verify_bundle "$candidate" || fail 'The built app failed identity or signature verification.'
[[ $(bundle_version "$candidate/Contents/Info.plist") == "$source_version" ]] ||
    fail 'The built app version differs from the source version.'

/bin/mkdir -p "$applications"
[[ -d "$applications" && ! -L "$applications" ]] || fail 'The user Applications path changed during the build.'
stage=$(/usr/bin/mktemp -d "$applications/.ops-local-install.XXXXXXXX")
trap '/bin/rm -rf -- "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
staged="$stage/Ops Local.app"
/usr/bin/ditto "$candidate" "$staged"
verify_bundle "$staged" || fail 'The staged copy failed identity or signature verification.'
OPS_SIGN_IDENTITY=- scripts/audit.sh "$staged"

# Serialize publication, including checking the identity of the app being
# exchanged. First installs still use a no-replace rename.
/usr/bin/xcrun clang -Wall -Wextra -Werror -x c -o "$stage/publish" - <<'C'
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    int lock = open(argv[3], O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0600);
    struct stat info;
    if (lock < 0 || fstat(lock, &info) != 0 || !S_ISREG(info.st_mode) ||
        flock(lock, LOCK_EX | LOCK_NB) != 0) return 1;
    if (!argv[4][0]) return renamex_np(argv[1], argv[2], RENAME_EXCL) == 0 ? 0 : 1;
    if (lstat(argv[2], &info) != 0 || !S_ISDIR(info.st_mode)) return 1;
    char identity[64];
    snprintf(identity, sizeof(identity), "%ju:%ju", (uintmax_t)info.st_dev, (uintmax_t)info.st_ino);
    if (strcmp(identity, argv[4]) != 0) return 1;
    return renamex_np(argv[1], argv[2], RENAME_SWAP) == 0 ? 0 : 1;
}
C
lock="$applications/.ops-local-publish.lock"
if $upgrade; then
    verify_bundle "$target" 2>/dev/null ||
        fail 'The installed app changed during the build. It was left untouched.'
    [[ $(bundle_version "$target/Contents/Info.plist") == "$installed_version" ]] ||
        fail 'The installed version changed during the build. It was left untouched.'
    backup=$(/usr/bin/mktemp -d "$applications/.ops-local-previous.XXXXXXXX")
    previous="$backup/Ops Local.app"
    # Keep this directory even if interrupted after swapping the app.
    /bin/mv "$staged" "$previous"
    require_closed
    "$stage/publish" "$previous" "$target" "$lock" "$installed_identity" ||
        fail "Could not exchange Ops Local. The installed app was left untouched. Candidate retained at $previous."
    printf 'Upgraded Ops Local from %s to %s at %s\n' "$installed_version" "$source_version" "$target"
    printf 'Previous app retained at %s\n' "$previous"
else
    "$stage/publish" "$staged" "$target" "$lock" "" ||
        fail 'Could not publish Ops Local. Any existing destination was left untouched.'
    printf 'Installed Ops Local %s at %s\n' "$source_version" "$target"
fi

if $open_app; then
    if app_is_closed; then
        /usr/bin/open "$target" || fail 'Ops Local was installed, but macOS could not open it.'
    elif [[ $? == 1 ]]; then
        echo 'Ops Local is already running. The new copy was left closed.'
    else
        echo 'Could not check for an existing Ops Local process. The new copy was left closed.' >&2
    fi
fi

#!/bin/bash
# Rehearse from an immutable Git tree with no shell profile, third-party
# utilities or provider credentials. Preserve the tested ZIP and logs locally.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
# Never export an enclosing checkout when running from an extracted tree.
if [[ ! -d .git || -L .git || "$(git rev-parse --show-toplevel 2>/dev/null)" != "$(pwd -P)" ||
      "$(git rev-parse --absolute-git-dir 2>/dev/null)" != "$(pwd -P)/.git" ]]; then
    echo 'A standalone Ops Local Git checkout is required. To build an extracted ZIP, run scripts/install-local.sh.' >&2
    exit 1
fi
ref=${1:-HEAD}
from_zip=false
if [[ "$ref" == --source-zip ]]; then
    from_zip=true
    ref=${2:-HEAD}
    [[ $# -le 2 ]] || exit 2
else
    [[ $# -le 1 ]] || exit 2
fi
commit=$(git rev-parse --verify --end-of-options "$ref^{commit}")
mkdir -p .build
work=$(mktemp -d "$PWD/.build/rehearsal.XXXXXXXX")
mkdir -p "$work"/{source,home,tmp,unpacked}
if "$from_zip"; then
    # Regenerate the expected bytes from the same commit. Check before extracting
    # so an archive with unexpected entries or a misleading checksum is rejected.
    git show "$commit:Info.plist" > "$work/version.plist"
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$work/version.plist")
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
    name="Ops-Local-$version-source"
    git archive --format=zip --prefix="$name/" --output="$work/$name.zip" "$commit"
    (cd "$work" && shasum -a 256 "$name.zip" > "$name.zip.sha256")
    for file in "$name.zip" "$name.zip.sha256"; do
        [[ -f "dist/$file" && ! -L "dist/$file" ]] &&
            cmp -s "$work/$file" "dist/$file" || { echo 'Source ZIP or checksum differs from the selected commit.' >&2; exit 1; }
    done
    # Stage a private copy and recheck it before extraction.
    cp "dist/$name.zip" "$work/source.zip"
    cmp -s "$work/source.zip" "$work/$name.zip"
    ditto -x -k "$work/source.zip" "$work/source"
    source_dir="$work/source/$name"
else
    git archive --format=tar "$commit" | tar -xf - -C "$work/source"
    source_dir="$work/source"
fi
scripts/audit.sh --source "$source_dir"
echo "Testing commit $commit in $work"
isolated() {
  env -i HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin LANG=en_US.UTF-8 "$@"
}
cd "$source_dir"
isolated python3 -B Tests/PreviewVerifierChecks.py
isolated scripts/test.sh
if [[ -x scripts/install-local.sh ]]; then
    applications="$work/home/Applications"
    target="$applications/Ops Local.app"
    mkdir "$applications"
    printf 'existing file\n' > "$work/occupied"
    cp "$work/occupied" "$target"
    if isolated scripts/install-local.sh --no-open; then
        echo 'Installer accepted an occupied file.' >&2
        exit 1
    fi
    cmp -s "$work/occupied" "$target"
    rm "$target"
    ln -s "$work/occupied" "$target"
    if isolated scripts/install-local.sh --no-open; then
        echo 'Installer accepted an occupied link.' >&2
        exit 1
    fi
    [[ $(readlink "$target") == "$work/occupied" ]]
    rm "$target"
    isolated scripts/install-local.sh --no-open
    [[ ! -e dist ]]
    isolated codesign --verify --deep --strict "$target"
    before=$(stat -f '%i' "$target")
    isolated scripts/install-local.sh --no-open
    [[ $(stat -f '%i' "$target") == "$before" ]]
    [[ -z $(find "$applications" -maxdepth 1 -name '.ops-local-install.*' -print) ]]
    if isolated scripts/install-local.sh --help | grep -q -- '--upgrade'; then
        source_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
        [[ $source_version != 0.0.0 ]]
        /usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 0.0.0' "$target/Contents/Info.plist"
        isolated codesign --force --sign - --timestamp=none "$target"
        if isolated scripts/install-local.sh --no-open; then
            echo 'Installer accepted an older installed version without explicit upgrade.' >&2
            exit 1
        fi
        [[ $(stat -f '%i' "$target") == "$before" ]]
        profile="$work/home/Library/Application Support/Ops Local/Profiles/handoff-check"
        mkdir -p "$profile"
        # Preserve a legacy default profile and a customized named profile.
        default_profile="$work/home/Library/Application Support/Ops Local"
        printf '%s\n' '{"history":true,"pill":false,"limit":10080}' > "$default_profile/quota-display.json"
        cat > "$profile/quota-display.json" <<'JSON'
{"history":false,"pill":true,"limit":10080,"design":{"mode":"Icons","theme":"Dark","opacity":77,
 "remaining":true,"order":["claude","codex"],"colors":{"codex":"Teal","claude":"Orange"}}}
JSON
        cat > "$profile/dashboard.json" <<'JSON'
{"order":[1,0,2,3,4,5,6,7],"hidden":[2],"columns":3,"showAI":false,"sent":true,
 "hiddenHome":["Git activity"],"homeList":true}
JSON
        # Seed the legacy samples schema directly, without starting the app.
        isolated /usr/bin/sqlite3 -batch -bail "$profile/history.sqlite3" <<'SQL'
CREATE TABLE samples (
  minute INTEGER PRIMARY KEY, "at" INTEGER NOT NULL,
  cpu REAL, user REAL, system REAL, load REAL, cores REAL, uptime REAL,
  total REAL, ram REAL, ram_pct REAL, wired REAL, compressed REAL, swap REAL, swap_total REAL,
  disk REAL, free REAL, disk_used REAL, read REAL, write REAL, download REAL, upload REAL, gpu REAL,
  battery REAL, cpu_temp_c REAL, gpu_temp_c REAL, battery_temp_c REAL, ssd_temp_c REAL,
  fan1_rpm REAL, fan2_rpm REAL, fan_count REAL, battery_health_pct REAL,
  battery_cycle_count REAL, ssd_life_remaining_pct REAL, ssd_media_errors REAL,
  ram_adjusted REAL, disk_available REAL, disk_reclaimable REAL
) STRICT;
INSERT INTO samples (minute, "at", cpu) VALUES (28000000, 1680000000, 24.5);
SQL
        printf '%s\n' '{"claude":{"enabled":false,"minutes":5}}' > "$profile/collection.json"
        printf '%s\n' '{"setupGuideCompleted":true}' > "$profile/onboarding.json"
        printf '%s\n' '[]' > "$profile/archive.json"
        (cd "$profile" && shasum -a 256 ./*.json ./history.sqlite3 ../../quota-display.json) > "$work/before-upgrade.sha256"
        # A local install must stay ad hoc even in a maintainer’s signing environment.
        isolated env OPS_SIGN_IDENTITY=unused-for-local-install scripts/install-local.sh --upgrade --no-open
        (cd "$profile" && shasum -a 256 -c "$work/before-upgrade.sha256")
        [[ $(stat -f '%i' "$target") != "$before" ]]
        [[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$target/Contents/Info.plist") == "$source_version" ]]
        backups=("$applications"/.ops-local-previous.*/Ops\ Local.app)
        [[ ${#backups[@]} == 1 && $(stat -f '%i' "${backups[0]}") == "$before" ]]
        isolated codesign --verify --deep --strict "$target"
        isolated codesign --verify --deep --strict "${backups[0]}"
        [[ $(isolated /usr/bin/sqlite3 -batch -bail -readonly "$profile/history.sqlite3" \
            'PRAGMA integrity_check; SELECT cpu FROM samples WHERE minute = 28000000;') == $'ok\n24.5' ]]
        [[ -z $(find "$applications" -maxdepth 1 -name '.ops-local-install.*' -print) ]]
    fi
fi
isolated scripts/package.sh
cd dist
archive=(Ops-Local-*-arm64-local.zip)
[[ ${#archive[@]} == 1 && -f "${archive[0]}" ]]
isolated shasum -a 256 -c "${archive[0]}.sha256"
isolated python3 -B ../scripts/verify-preview.py "${archive[0]}" "${archive[0]}.sha256"
isolated ditto -x -k "${archive[0]}" "$work/unpacked"
app="$work/unpacked/Ops Local.app"
isolated codesign --verify --deep --strict "$app"
isolated codesign --verify --strict "$app/Contents/MacOS/ops-sensors"
isolated ../scripts/audit.sh "$app"
cmp ../LICENSE "$app/Contents/Resources/LICENSE"
cmp ../NOTICE.md "$app/Contents/Resources/NOTICE.md"
isolated "$app/Contents/MacOS/OpsLocal" --check-install

# Exercise the actual packaged command in the same clean home with fake quotas.
binary="$app/Contents/MacOS/OpsLocal"
library="$work/home/Library/Application Support/Ops Local"
named="$library/Profiles/handoff-check/claude-limits.json"
default="$library/claude-limits.json"
reset=$(( $(date +%s) + 3600 ))
fixture() {
    printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s}}}\n' "$1" "$reset"
}
fixture 35 | isolated "$binary" --profile Handoff-Check --claude-statusline
[[ -f "$named" && ! -e "$default" ]]
fixture 64 | isolated "$binary" --claude-statusline
[[ $(plutil -extract limits.five_hour.used_percentage raw "$named") == 35 ]]
[[ $(plutil -extract limits.five_hour.used_percentage raw "$default") == 64 ]]
[[ $(stat -f '%Lp' "$named") == 600 && $(stat -f '%Lp' "$default") == 600 ]]
if fixture 88 | isolated "$binary" --claude-statusline --profile Handoff-Check; then
    echo 'Invalid status-line arguments reached a packaged profile.' >&2
    exit 1
fi
[[ $(plutil -extract limits.five_hour.used_percentage raw "$named") == 35 ]]
[[ $(plutil -extract limits.five_hour.used_percentage raw "$default") == 64 ]]
echo "Verified clean build, extraction and local launch checks for commit $commit."

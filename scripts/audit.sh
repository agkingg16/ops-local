#!/bin/bash
# Reject unknown bundle contents, development paths, and common credential formats.
set -euo pipefail
scan() {
    # Match concrete paths and tokens so the scanner can audit its own source.
    local markers='/Users/[A-Za-z0-9_.-]+/|/private/var/folders/[a-z0-9]{2}/[a-z0-9_]{8,}/|BEGIN [A-Z ]*PRIVATE KEY|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[a-zA-Z0-9_-]{24,}|sk-ant-[a-zA-Z0-9_-]{20,}|AIza[A-Za-z0-9_-]{30,}|AKIA[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{16,}'
    local result=0
    LC_ALL=C grep -aqE "$markers" "$1" || result=$?
    case "$result" in
        1) return 0 ;;
        0) echo 'Sensitive marker in distribution candidate.' >&2 ;;
        *) echo 'Distribution candidate could not be scanned.' >&2 ;;
    esac
    return 1
}


# Preserve both MIT grants, including attribution and warranty text. Pin only
# the common grant so the notice can grow and forks can add copyright lines.
check_licenses() {
    local dir="$1" file digest
    grep -Fxq 'MIT License' "$dir/LICENSE" &&
        grep -Fxq 'Copyright (c) 2026 Ops Local contributors' "$dir/LICENSE" &&
        grep -Fxq 'Copyright (c) 2019 Serhiy Mytrovtsiy' "$dir/NOTICE.md" || {
        echo 'Missing MIT license attribution.' >&2; exit 1
    }
    for file in LICENSE NOTICE.md; do
        digest=$(LC_ALL=C sed -n '/^Permission is hereby granted/,$p' "$dir/$file" | shasum -a 256)
        [[ ${digest%% *} == 89807acf2309bd285f033404ee78581602f3cd9b819a16ac2f0e5f60ff4a473e ]] || {
            echo "Missing or altered MIT terms in $file." >&2; exit 1
        }
    done
}

# Require the bundle identity used by the installer and signed update verifier.
check_identity() {
    local info="$1" version
    version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")
    [[ $version =~ ^(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})$ &&
       $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info") == local.opslocal.monitor &&
       $(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info") == OpsLocal &&
       $(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "$info") == APPL ]] || {
        echo 'Invalid Ops Local identity or upgrade version.' >&2; exit 1
    }
}

if [[ "${1:-}" == --source ]]; then
    source_dir="${2:?Provide an extracted source directory}"
    test -d "$source_dir"
    [[ ! -L "$source_dir" ]]
    for folder in Sources Sensors Tests scripts; do
        [[ -d "$source_dir/$folder" && ! -L "$source_dir/$folder" ]] || {
            echo "Missing or linked source directory: $folder" >&2; exit 1
        }
    done
    # Check the extracted tree itself. Compiling Sources/*.swift alone can
    # silently omit a feature that was left out of a Git archive.
    for path in LICENSE CONTRIBUTING.md SECURITY.md Info.plist README.md AI_SETUP.md CLAUDE_CODE.md NOTICE.md PRIVACY.md \
        Sources/{main,Menu,Storage,ProfilePicker,Dashboard,DashboardPreferences,HomeHub,Widgets,AIWindow,SavedQuestions,ConversationArchive,LayoutTransfer,HistoryTransfer}.swift \
        Sources/{BackgroundCollection,AppActivity,UsageMetadata,QuotaDashboard,DuetPanelReader,Connections}.swift \
        Sources/{ClaudeStatus,Codex,GeminiStatus,GeminiSessions,AppUpdates,LiveStore,History,LocalChat,Sampler,Capacity}.swift \
        Sources/{WorkflowResults,ActivityTimeline,GitActivity,ScheduledReports,SensorProbe,HardwareAlerts,HardwareReport,Diagnostics}.swift \
        Sensors/{main.c,health.h} scripts/{Icon.swift,verify-preview.py} Tests/PreviewVerifierChecks.py \
        Tests/{ProfileChecks,AskChecks,ConnectionChecks,SensorProbeChecks,HistoryTests,LocalChatChecks}.swift \
        Tests/{ClaudeStatusChecks,CodexChecks,GeminiStatusChecks}.swift \
        scripts/{audit,source,verify-clean,finalize-release,install-local,preflight,package,test}.sh; do
        [[ -f "$source_dir/$path" && ! -L "$source_dir/$path" && -s "$source_dir/$path" ]] || {
            echo "Missing, empty or linked source file: $path" >&2; exit 1
        }
        if [[ $path == scripts/*.sh && ! -x "$source_dir/$path" ]]; then
            echo "Source script is not executable: $path" >&2; exit 1
        fi
    done
    check_identity "$source_dir/Info.plist"
    check_licenses "$source_dir"
    entries=$(mktemp)
    trap 'rm -f "$entries"' EXIT
    find "$source_dir" -mindepth 1 -print0 > "$entries"
    while IFS= read -r -d '' path; do
        [[ ! -L "$path" ]] || { echo 'Unexpected link in source package.' >&2; exit 1; }
        if [[ -d "$path" ]]; then
            case "${path#"$source_dir/"}" in
                .github|.github/workflows|Sources|Tests|Sensors|scripts) continue ;;
                *) echo 'Unexpected source directory.' >&2; exit 1 ;;
            esac
        fi
        [[ -f "$path" ]] || { echo 'Unexpected special file in source package.' >&2; exit 1; }
        case "${path#"$source_dir/"}" in
            .gitignore|LICENSE|SECURITY.md|CONTRIBUTING.md|.github/workflows/check.yml|Info.plist|README.md|AI_SETUP.md|CLAUDE_CODE.md|NOTICE.md|PRIVACY.md|Sources/*.swift|Tests/*.swift|Tests/PreviewVerifierChecks.py|scripts/*.swift|scripts/*.sh|scripts/verify-preview.py|Sensors/*.c|Sensors/*.h) ;;
            *) echo 'Unexpected source file.' >&2; exit 1 ;;
        esac
        scan "$path"
    done < "$entries"
    echo 'Source contents and sensitive-marker checks passed.'
    exit 0
fi

signed=false
stapled=false
if [[ ${1:-} == --stapled ]]; then signed=true; stapled=true; shift; fi
if [[ ${1:-} == --signed ]]; then signed=true; shift; fi
if [[ ${OPS_SIGN_IDENTITY:--} != - ]]; then signed=true; fi
app="${1:?Provide a built .app, --signed APP, --stapled APP or --source DIRECTORY}"
test -d "$app/Contents"
[[ ! -L "$app" ]]
entries=$(mktemp)
trap 'rm -f "$entries"' EXIT
find "$app" -mindepth 1 -print0 > "$entries"
while IFS= read -r -d '' path; do
    [[ ! -L "$path" ]] || { echo 'Unexpected link in bundle.' >&2; exit 1; }
    if [[ -d "$path" ]]; then
        case "${path#"$app/"}" in
            Contents|Contents/MacOS|Contents/Resources|Contents/_CodeSignature) continue ;;
            *) echo 'Unexpected bundle directory.' >&2; exit 1 ;;
        esac
    fi
    [[ -f "$path" ]] || { echo 'Unexpected special file in bundle.' >&2; exit 1; }
done < "$entries"
for path in Info.plist MacOS/OpsLocal MacOS/ops-sensors Resources/OpsLocal.icns Resources/LICENSE Resources/{AI_SETUP,CLAUDE_CODE,PRIVACY,NOTICE}.md _CodeSignature/CodeResources; do
    [[ -s "$app/Contents/$path" ]] || { echo "Missing bundle file: $path" >&2; exit 1; }
done
check_identity "$app/Contents/Info.plist"
check_licenses "$app/Contents/Resources"
for binary in "$app/Contents/MacOS/OpsLocal" "$app/Contents/MacOS/ops-sensors"; do
    [[ -x "$binary" && $(lipo -archs "$binary") == arm64 ]] || { echo 'Expected Apple Silicon executable.' >&2; exit 1; }
done
while IFS= read -r -d '' path; do
    [[ ! -d "$path" ]] || continue
    case "${path#"$app/Contents/"}" in
        CodeResources)
            # Only a post-notarization audit can admit the additional ticket.
            "$stapled" || { echo 'Unexpected ticket. Use --stapled for notarized apps.' >&2; exit 1; }
            ;;
        Info.plist|MacOS/OpsLocal|MacOS/ops-sensors|Resources/OpsLocal.icns|Resources/LICENSE|Resources/AI_SETUP.md|Resources/CLAUDE_CODE.md|Resources/PRIVACY.md|Resources/NOTICE.md|_CodeSignature/CodeResources) ;;
        *) echo "Unexpected bundle file: $(basename "$path")" >&2; exit 1 ;;
    esac
    scan "$path"
done < "$entries"
for binary in "$app/Contents/MacOS/"*; do
    libraries=$(otool -L "$binary")
    if printf '%s\n' "$libraries" | tail -n +2 | grep -Ev '^[[:space:]]+(/System/Library/|/usr/lib/|@rpath/libswift)' ; then
        echo 'Unexpected dependency.' >&2; exit 1
    fi
done
/usr/bin/codesign --verify --deep --strict --test-requirement '=identifier "local.opslocal.monitor"' "$app"
/usr/bin/codesign --verify --strict "$app/Contents/MacOS/ops-sensors"
if "$signed"; then
    # Match the two Developer ID identities trusted by AppUpdates.swift.
    # A matching signature alone does not establish notarization.
    team=$(/usr/bin/codesign --display --verbose=2 "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
    [[ $team =~ ^[A-Z0-9]{10}$ ]] || { echo 'Missing signing team.' >&2; exit 1; }
    rule='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    rule="$rule and certificate leaf[subject.OU] = \"$team\""
    /usr/bin/codesign --verify --strict --test-requirement "=$rule and identifier \"local.opslocal.monitor\"" "$app"
    /usr/bin/codesign --verify --strict --test-requirement "=$rule and identifier \"ops-sensors\"" "$app/Contents/MacOS/ops-sensors"
    if "$stapled"; then
        ticket="$app/Contents/CodeResources"
        [[ -s "$ticket" && $(stat -f '%z' "$ticket") -le 65536 ]] || {
            echo 'Missing or oversized notarization ticket.' >&2; exit 1
        }
        /usr/bin/codesign --verify --strict --test-requirement '=notarized' "$app"
        echo 'Matching Developer ID signatures, notarization requirement and ticket presence verified.'
    else
        echo 'Matching Developer ID signatures verified. Notarization must be checked separately.'
    fi
fi
echo 'Bundle contents and dependency checks passed.'

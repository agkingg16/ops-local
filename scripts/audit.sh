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

if [[ "${1:-}" == --source ]]; then
    source_dir="${2:?Provide an extracted source directory}"
    test -d "$source_dir"
    [[ ! -L "$source_dir" ]]
    for path in LICENSE CONTRIBUTING.md SECURITY.md Info.plist README.md AI_SETUP.md CLAUDE_CODE.md NOTICE.md PRIVACY.md scripts/{source,verify-clean,package,test}.sh; do
        [[ -f "$source_dir/$path" && ! -L "$source_dir/$path" ]] || { echo 'Missing source file.' >&2; exit 1; }
    done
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

app="${1:?Provide a built .app or --source DIRECTORY}"
test -d "$app/Contents"
if [[ -n $(find "$app" ! -type d ! -type f -print -quit) ]]; then
    echo 'Unexpected link or special file.' >&2
    exit 1
fi
for path in Info.plist MacOS/OpsLocal MacOS/ops-sensors Resources/OpsLocal.icns Resources/LICENSE Resources/{AI_SETUP,CLAUDE_CODE,PRIVACY,NOTICE}.md _CodeSignature/CodeResources; do
    [[ -s "$app/Contents/$path" ]] || { echo "Missing bundle file: $path" >&2; exit 1; }
done
for binary in "$app/Contents/MacOS/OpsLocal" "$app/Contents/MacOS/ops-sensors"; do
    [[ -x "$binary" && $(lipo -archs "$binary") == arm64 ]] || { echo 'Expected Apple Silicon executable.' >&2; exit 1; }
done
while IFS= read -r -d '' path; do
    case "${path#"$app/Contents/"}" in
        Info.plist|MacOS/OpsLocal|MacOS/ops-sensors|Resources/OpsLocal.icns|Resources/LICENSE|Resources/AI_SETUP.md|Resources/CLAUDE_CODE.md|Resources/PRIVACY.md|Resources/NOTICE.md|_CodeSignature/CodeResources) ;;
        *) echo "Unexpected bundle file: $(basename "$path")" >&2; exit 1 ;;
    esac
    scan "$path"
done < <(find "$app" ! -type d -print0)
for binary in "$app/Contents/MacOS/"*; do
    libraries=$(otool -L "$binary")
    if printf '%s\n' "$libraries" | tail -n +2 | grep -Ev '^[[:space:]]+(/System/Library/|/usr/lib/|@rpath/libswift)' ; then
        echo 'Unexpected dependency.' >&2; exit 1
    fi
done
echo 'Bundle contents and dependency checks passed.'

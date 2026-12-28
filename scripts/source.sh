#!/bin/bash
# Create the offline source handoff from one committed tree.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
# Never export an enclosing checkout when running from an extracted tree.
if [[ ! -d .git || -L .git || "$(git rev-parse --show-toplevel 2>/dev/null)" != "$(pwd -P)" ||
      "$(git rev-parse --absolute-git-dir 2>/dev/null)" != "$(pwd -P)/.git" ]]; then
    echo 'A standalone Ops Local Git checkout is required. To build an extracted ZIP, run scripts/install-local.sh.' >&2
    exit 1
fi
commit=$(git rev-parse --verify HEAD)
[[ -z "$(git status --porcelain)" ]] || { echo 'Use a clean checkout.' >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1
mkdir -p .build dist
work=$(mktemp -d "$PWD/.build/source.XXXXXXXX")
name="Ops-Local-$version-source"
git ls-tree -r "$commit" | awk '$1 != "100644" && $1 != "100755" { invalid = 1 } END { exit invalid }' || {
  echo "Only regular files may enter this source archive." >&2
  exit 1
}
git archive --format=zip --prefix="$name/" --output="$work/$name.zip" "$commit"
unzip -tq "$work/$name.zip"
mkdir "$work/extracted"
ditto -x -k "$work/$name.zip" "$work/extracted"
scripts/audit.sh --source "$work/extracted/$name"
(cd "$work" && shasum -a 256 "$name.zip" > "$name.zip.sha256")
[[ ! -L dist ]]
for file in "$name.zip" "$name.zip.sha256"; do
  if [[ -L "dist/$file" ]] || { [[ -e "dist/$file" ]] && ! cmp -s "$work/$file" "dist/$file"; }; then
    echo "A different dist/$file exists. Candidate retained in $work." >&2
    exit 1
  fi
done
for file in "$name.zip" "$name.zip.sha256"; do
  if ! (cd dist && ln "$work/$file" . 2>/dev/null); then
    [[ -f "dist/$file" && ! -L "dist/$file" ]] && cmp -s "$work/$file" "dist/$file" || {
      echo "Could not publish dist/$file. Candidate retained in $work." >&2
      exit 1
    }
  fi
done
echo "Built dist/$name.zip from $commit"

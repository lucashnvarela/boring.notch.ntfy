#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .local
root="$PWD/.local"
rev=$(git rev-parse --verify "${1:-HEAD}^{commit}")
src=$(mktemp -d "$root/source.XXXXXX")
git -C .. archive "$rev" | tar -xf - -C "$src"
python3 scripts/prepare.py "$src"
# Keep one comparison build beside the fork without replacing its executable.
if [[ ${BENCH_UPSTREAM:-0} == 1 ]]; then
    root="$root/upstream"
    mkdir -p "$root"
fi
args=(CODE_SIGNING_ALLOWED=NO)
if [[ -n ${SPM_CACHE:-} ]]; then args+=(-clonedSourcePackagesDirPath "$SPM_CACHE"); fi
(cd "$src" && xcodebuild -scheme boringNotch -configuration Release -destination 'platform=macOS' \
    -derivedDataPath "$root/build" "${args[@]}" build) > "$root/build.log" 2>&1 || {
    grep -E 'error:|BUILD FAILED' "$root/build.log" | tail -15; exit 1;
}
app="$root/build/Build/Products/Release/Boring Notch.app"
test "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" = theboringteam.boringnotch.profiling
printf '%s\n' "$rev" > "$root/revision"
echo "$app"

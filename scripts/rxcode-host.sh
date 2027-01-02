#!/bin/bash
# Install the released host in this job's temporary directory on a fresh runner.
set -euo pipefail
: "${RXCODE_SDK_REVISION:?Set RXCODE_SDK_REVISION to the released host commit}"
: "${RUNNER_TEMP:?Missing runner temp directory}"
repo=https://github.com/rxtech-lab/rxcode
tag=$(git ls-remote --tags "$repo.git" | awk -v sha="$RXCODE_SDK_REVISION" '
  $1 == sha {
    sub(/\^\{\}$/, "", $2)
    if ($2 ~ /^refs\/tags\/v[0-9]+\.[0-9]+\.[0-9]+$/) print substr($2, 11)
  }')
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "::error::Expected one stable RxCode release tag at RXCODE_SDK_REVISION." >&2
  exit 1
}
work=$(mktemp -d "$RUNNER_TEMP/flowcy-host.XXXXXXXX")
echo "Installing Flowcy $tag for acceptance" >&2
curl -q -fsSL --retry 3 --proto '=https' --proto-redir '=https' \
  "$repo/releases/download/$tag/Flowcy.dmg" -o "$work/Flowcy.dmg"
hdiutil attach -readonly -nobrowse -mountpoint "$work/volume" "$work/Flowcy.dmg" >&2
trap 'hdiutil detach "$work/volume" >&2' EXIT
ditto "$work/volume/Flowcy.app" "$work/Flowcy.app"
test "$(plutil -extract CFBundleShortVersionString raw -o - "$work/Flowcy.app/Contents/Info.plist")" = "${tag#v}"
printf '%s\n' "$work/Flowcy.app"

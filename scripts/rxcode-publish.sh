#!/bin/bash
set -euo pipefail
scripts=$(cd "$(dirname "$0")" && pwd)
cd "$1"
run=$(mktemp -d)
trap 'rm -rf "$run"' EXIT
id=app.rxlab.extensions.flowcycut
base=https://flowcy.dev/api/v1
api="$base/admin/extensions/releases"
digest=$(shasum -a 256 FlowcyCut.zip | cut -d' ' -f1)
version=$(jq -er .version signature.json)
test "$digest" = "$(jq -er .sha256 signature.json)"
test "$(jq -er .id signature.json)" = "$id"
test "$version" = "${RELEASE_TAG#v}"
test "$(jq -er .pluginApi signature.json)" = 2.1
key=$(jq -er .keyId signature.json)
[[ "$key" =~ ^fc-[a-f0-9]{32}$ && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
jq -es '.[0] as $meta | .[1] | .id==$meta.id and .version==$meta.version and .pluginApi==$meta.pluginApi
  and .sha256==$meta.sha256 and .cdhashes==$meta.cdhashes' metadata.json signature.json >/dev/null
check_release() {
  jq -e --arg id "$id" --arg version "$version" --arg key "$key" --arg sha "$digest" \
    --arg state "$1" --arg release "$2" '
    .release | .id==$id and .version==$version and .sha256==$sha and .pluginApi=="2.1"
    and .releaseId==$release and .releaseStatus==$state and .keyId==$key
    and .signatureVerification.status=="verified"' >/dev/null
}
post() {
  : "${FLOWCY_EXTENSION_TOKEN:?Dedicated publisher token required}"
  curl -q -fsS --proto '=https' -H "Authorization: Bearer $FLOWCY_EXTENSION_TOKEN" \
    -H 'Content-Type: application/json' -d "$2" "$api$1"
}
# Probe the anonymous route without following redirects or using a local curl configuration.
verify_unavailable() {
  local target=$1 expected=$2 status
  status=$(curl -q -sS --proto '=https' -o "$run/status.json" -w '%{http_code}' \
    "$base/extensions/$id/releases/$target/download?marketplace=1")
  if [[ "$status" != "$expected" ]]; then
    echo "Unexpected public download status for FlowcyCut $target ($status, expected $expected)." >&2
    return 1
  fi
  if [[ "$expected" == 410 ]]; then
    jq -e '.releaseStatus=="yanked"' "$run/status.json" >/dev/null
  else
    jq -e '.error=="Extension release not found"' "$run/status.json" >/dev/null
  fi
  curl -q -fsS --proto '=https' "$base/extensions?pluginApi=2.1&marketplace=1&arch=arm64" |
    jq -e --arg id "$id" --arg version "$target" \
      '(.extensions | type == "array") and all(.extensions[]; .id!=$id or .version!=$version)' >/dev/null
}
verify_public() {
  curl -q -fsSL --proto '=https' "$base/extensions/$id/releases/$version/download?marketplace=1" -o "$run/public.zip"
  test "$(shasum -a 256 "$run/public.zip" | cut -d' ' -f1)" = "$digest"
  curl -q -fsSL --proto '=https' "$base/extensions?pluginApi=2.1&marketplace=1&arch=arm64" |
    jq -e --arg id "$id" --arg version "$version" --arg sha "$digest" --arg key "$key" \
      'any(.extensions[]; .id==$id and .version==$version and .sha256==$sha and .pluginApi=="2.1"
        and .keyId==$key and .releaseStatus=="published" and .signatureVerification.status=="verified")'
  curl -q -fsSL --proto '=https' "$base/extensions?pluginApi=2.0&marketplace=1&arch=arm64" |
    jq -e --arg id "$id" '(.extensions | type == "array") and all(.extensions[]; .id!=$id)'
}
verify_withdrawal() {
  local prior=$1
  [[ "$prior" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  jq -en --arg prior "$prior" --arg fix "$version" \
    'def parts: split(".") | map(tonumber); ($prior | parts) < ($fix | parts)' >/dev/null
  verify_unavailable "$prior" 410
}
if [[ "$2" == promote || "$2" == verify-recovery ]]; then
  jq -es --arg sha "$digest" -f "$scripts/rxcode-acceptance.jq" acceptance.json >/dev/null
fi
case "$2" in
  candidate)
    response=$(post "" "$(jq -s '.[0] * .[1]' metadata.json signature.json)")
    if ! jq -e '.alreadyPublished' <<< "$response" >/dev/null; then
      release=$(jq -er .releaseId <<< "$response")
      [[ "$release" =~ ^[a-zA-Z0-9_-]+$ ]]
      curl -q -fsS --proto '=https' -H 'Content-Type: application/zip' --upload-file FlowcyCut.zip "$(jq -er .uploadUrl <<< "$response")"
      response=$(post "/$release/confirm" '{}')
    else
      release=$(jq -er .release.releaseId <<< "$response")
      [[ "$release" =~ ^[a-zA-Z0-9_-]+$ ]]
    fi
    check_release candidate "$release" <<< "$response"
    verify_unavailable "$version" 404
    echo "release=$release" >> "$GITHUB_OUTPUT"
    ;;
  promote)
    test "$digest" = "$ACCEPTED_SHA256"
    [[ "$CANDIDATE_ID" =~ ^[a-zA-Z0-9_-]+$ ]]
    if [[ -n "${FLOWCYCUT_WITHDRAWN_VERSION:-}" ]]; then
      verify_withdrawal "$FLOWCYCUT_WITHDRAWN_VERSION"
    fi
    post "/$CANDIDATE_ID/promote" "$(jq '{sha256}' signature.json)" | check_release published "$CANDIDATE_ID"
    verify_public
    if [[ -n "${FLOWCYCUT_WITHDRAWN_VERSION:-}" ]]; then
      verify_withdrawal "$FLOWCYCUT_WITHDRAWN_VERSION"
    fi
    ;;
  verify-recovery)
    # This operation is read only. The existing publisher dashboard handles withdrawal.
    prior=${3:?Supply the withdrawn version without the v prefix}
    verify_withdrawal "$prior"
    verify_public
    echo "Verified withdrawal of $prior and public replacement $version ($digest)."
    ;;
  *) exit 2 ;;
esac

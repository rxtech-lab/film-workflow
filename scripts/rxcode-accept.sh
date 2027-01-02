#!/bin/bash
set -euo pipefail
# Run on an isolated Apple Silicon runner with the released host.
out=$(cd "$1" && pwd)
: "${RXCODE_RELEASE_APP:?Select the released RxCode application on the clean runner}"
test "$(uname -m)" = arm64
os=$(sw_vers -productVersion)
if [[ ! "$os" =~ ^([0-9]+)\.([0-9]+)(\.[0-9]+)?$ ]] ||
   (( BASH_REMATCH[1] < 26 || (BASH_REMATCH[1] == 26 && BASH_REMATCH[2] < 2) )); then
  echo "Installed acceptance requires macOS 26.2 or newer." >&2
  exit 1
fi
codesign --verify --deep --strict -R '=identifier "app.rxlab.flowcy.code" and anchor apple generic and certificate leaf[subject.OU] = "T7GYB573Y6" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$RXCODE_RELEASE_APP"
test "$(plutil -extract FlowcyCutAcceptanceVersion raw -o - "$RXCODE_RELEASE_APP/Contents/Info.plist")" = 1
host="$RXCODE_RELEASE_APP/Contents/MacOS/Flowcy"
test -x "$host"
for file in scenes.json fixture-0.mp3 fixture-1.mp3; do
  test -s "$out/$file"
done
digest=$(shasum -a 256 "$out/FlowcyCut.zip" | cut -d' ' -f1)
jq -e --arg sha "$digest" --arg version "${RELEASE_TAG#v}" '
  .sha256 == $sha and .version == $version and .id == "app.rxlab.extensions.flowcycut"
  and .pluginApi == "2.1" and (.keyId | test("^fc-[a-f0-9]{32}$"))' "$out/signature.json" >/dev/null
# A recycled runner must never satisfy a job with a previous report.
run=$(mktemp -d "$out/check.XXXXXXXX")
trap 'rm -rf "$run"' EXIT
nonce=$(uuidgen)
TMPDIR="$run/" "$host" --flowcycut-acceptance prepare "$out" "$nonce"
TMPDIR="$run/" "$host" --flowcycut-acceptance resume "$out" "$nonce" > "$run/playback.log"
sed -n 's/^FLOWCYCUT_REPORT //p' "$run/playback.log" > "$run/report.json"
test "$digest" = "$(shasum -a 256 "$out/FlowcyCut.zip" | cut -d' ' -f1)"
test -f "$run/report.json" && ! test -L "$run/report.json" || exit 1
jq -es --arg sha "$digest" -f "$(dirname "$0")/rxcode-acceptance.jq" "$run/report.json" >/dev/null
mv -f "$run/report.json" "$out/acceptance.json"
echo "digest=$digest" >> "$GITHUB_OUTPUT"

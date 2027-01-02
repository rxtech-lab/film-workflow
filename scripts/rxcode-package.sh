#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RXCODE_CLI:?Set RXCODE_CLI to the pinned rxcode-extension binary}"
test "$(uname -m)" = arm64
out=$1
motion=${MOTIONSWIFT_ROOT:-$PWD/../MotionSwift}
version=$2
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid extension version." >&2; exit 1; }
test "$(git -C "$motion" rev-parse HEAD)" = "$(cat RxCodeExtension/motion-revision)"
git -C "$motion" apply --reverse --check "$PWD/RxCodeExtension/portable-renderer.patch"
signer=${SIGNING_CERTIFICATE_NAME:--}
mkdir -p "$out"
stage=$(mktemp -d "$out/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/source"
cp -R RxCodeExtension/{Sources,README.md,Extension.swift} "$stage/source/"
cp Packages/RxFilmCore/Sources/FilmCore/Shared/Flowcy/FilmFlowcyProviding.swift "$stage/source/Sources/"
jq --arg v "$version" '.version=$v' RxCodeExtension/extension.json > "$stage/source/extension.json"
app="$stage/FlowcyCut.app"
"$RXCODE_CLI" build "$stage/source" --output "$app"
service="$app/Contents/Extensions/Service.appex"
bin="$service/Contents/Resources/Renderer"
mkdir -p "$bin"
export PKG_CONFIG_PATH="$motion/native/pkgconfig:${PKG_CONFIG_PATH:-}"
swift build --package-path "$motion" -c release --product motionswift
products=$(swift build --package-path "$motion" -c release --show-bin-path)
cp "$products/motionswift" "$bin/"
cp -R RxCodeExtension/Resources/* "$service/Contents/Resources/"
cp "$motion/LICENSE" "$bin/"
for module in MotionPortable MotionRuntime; do
  ditto "$products/MotionSwift_$module.bundle" "$bin/MotionSwift_$module.bundle"
done
PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$motion/scripts" python3 - "$bin" <<'PY'
import shutil, sys
from pathlib import Path
from media_tools import relocate_media_tools
root = Path(sys.argv[1])
relocate_media_tools({tool: Path(shutil.which(tool)) for tool in ("ffmpeg","ffprobe")},
                     root, root/"lib", root/"notices")
PY
options=(--force --sign "$signer" --options runtime)
if [[ "$signer" == - ]]; then options+=(--timestamp=none); else options+=(--timestamp); fi
for file in "$bin"/lib/*.dylib "$bin"/{ffmpeg,ffprobe,motionswift}; do
  lipo "$file" -verify_arch arm64
  if [[ "$signer" == - ]]; then codesign -f -s - "$file"; else codesign "${options[@]}" "$file"; fi
done
codesign "${options[@]}" --preserve-metadata=entitlements "$service"
codesign "${options[@]}" "$app"
if [[ "$signer" != - ]]; then
  ditto -c -k --norsrc --keepParent "$app" "$stage/notary.zip"
  xcrun notarytool submit "$stage/notary.zip" --apple-id "$APPLE_ID" --password "$APPLE_ID_PWD" --team-id "$APPLE_TEAM_ID" --wait
  xcrun stapler staple "$app"
fi
"$RXCODE_CLI" package "$app" --output "$out/FlowcyCut.zip" > "$out/metadata.json"
if [[ "$signer" != - ]]; then
  umask 077
  cert="$stage/certificate.json"
  printf '%s' "${FLOWCY_EXTENSION_CERTIFICATE:?Dedicated certificate required}" > "$cert"
  unset FLOWCY_EXTENSION_CERTIFICATE
  pins="$RXCODE_ROOT/Packages/Sources/RxCodeExtensionDistribution/Resources/production-trust.json"
  jq -es '.[0] as $cert | .[1] as $pins | $cert.scope=="flowcycut" and $cert.format=="flowcy-extension-v1" and $cert.keyId==$pins.flowcyCut and $pins.keys[$cert.keyId]==$cert.publicKey and $pins.appleSigning=="developerID"' "$cert" "$pins" >/dev/null
  "$RXCODE_CLI" sign --metadata "$out/metadata.json" --certificate "$cert" --output "$out/signature.json"
  jq .keys "$pins" > "$out/keys.json"
else
  keys=$("$RXCODE_CLI" keygen)
  EXTENSION_PRIVATE_KEY=$(jq -er .privateKey <<< "$keys")
  export EXTENSION_PRIVATE_KEY
  export EXTENSION_KEY_ID=fixture
  jq '{fixture:.publicKey}' <<< "$keys" > "$out/keys.json"
  "$RXCODE_CLI" sign --metadata "$out/metadata.json" --key-env EXTENSION_PRIVATE_KEY --key-id "$EXTENSION_KEY_ID" --output "$out/signature.json"
fi
"$RXCODE_CLI" verify --archive "$out/FlowcyCut.zip" --envelope "$out/signature.json" --keys "$out/keys.json"
unzip -l "$out/FlowcyCut.zip" | tail -1
wc -c "$out/FlowcyCut.zip"

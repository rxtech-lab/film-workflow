#!/bin/bash
# Stage the CLI without the editor, reusing the archive's signed tools and resources.
set -euo pipefail
src="${APP_PATH:-output/output.xcarchive/Products/Applications/film-workflow.app}/Contents"
out="${CLI_OUTPUT:-output/cli}"
app="$out/FilmStudioCore.app"
: "${SIGNING_CERTIFICATE_NAME:?Set the signing identity or - for local testing}"
mkdir -p "$out"
mkdir "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
for helper in filmstudio-core MLXVideoWorker; do
  ditto "$src/MacOS/$helper" "$app/Contents/MacOS/$helper"
done
for resource in MotionSwift_Motion{Compiler,Portable,Runtime}.bundle \
    RxVideoEditor_VideoEditorCore.bundle RxVideoEffects_VideoEffectsCore.bundle \
    mlx-swift_Cmlx.bundle {Wan,Diffusers}{Dependencies.txt,Worker.py} WanCheckpoints.json; do
  ditto "$src/Resources/$resource" "$app/Contents/Resources/$resource"
done
python3 - "$src/Info.plist" "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'rb') as f:
    host = plistlib.load(f)
info = {key: host[key] for key in ('CFBundleShortVersionString', 'CFBundleVersion',
                                  'LSMinimumSystemVersion', 'SUPublicEDKey')}
info.update(CFBundleIdentifier='rxlab.film-workflow.core', CFBundlePackageType='APPL',
            CFBundleExecutable='filmstudio-core', CFBundleName='FilmStudioCore', LSBackgroundOnly=True)
with open(sys.argv[2], 'wb') as f:
    plistlib.dump(info, f)
PY
if [[ "$SIGNING_CERTIFICATE_NAME" == - ]]; then
  codesign --force --sign - "$app/Contents/MacOS/MLXVideoWorker"
  codesign --force --sign - "$app"
else
  codesign --force --options runtime --timestamp --sign "$SIGNING_CERTIFICATE_NAME" "$app"
fi
codesign --verify --strict --deep "$app"
core="$app/Contents/MacOS/filmstudio-core"
version=$(plutil -extract CFBundleShortVersionString raw "$src/Info.plist")
ln -s FilmStudioCore.app/Contents/MacOS/filmstudio-core "$out/filmstudio-core"
for launcher in "$core" "$out/filmstudio-core"; do
  "$launcher" --version | python3 -c 'import json,sys; v=json.load(sys.stdin); assert v["distribution"]=="standalone" and v["coreVersion"]==sys.argv[1], v' "$version"
done
"$src/MacOS/filmstudio-core" --version | python3 -c 'import json,sys; v=json.load(sys.stdin); assert v["distribution"]=="embedded" and v["coreVersion"]==sys.argv[1], v' "$version"
ditto -c -k --keepParent "$app" "$out/filmstudio-core-macos-arm64.zip"

#!/bin/bash
# Stage the CLI without the editor, reusing the archive's signed tools and resources.
set -euo pipefail
src="${APP_PATH:-output/output.xcarchive/Products/Applications/FlowcyCut.app}/Contents"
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
    RxVideoEditor_VideoEditorCore.bundle RxVideoEditor_VideoEffectsCore.bundle \
    mlx-swift_Cmlx.bundle {Wan,Diffusers}{Dependencies.txt,Worker.py} WanCheckpoints.json; do
  ditto "$src/Resources/$resource" "$app/Contents/Resources/$resource"
done
# MotionCompiler selects its tools at compile time. Only trim the staged
# ARM64 CLI, leaving the signed desktop application and SwiftPM cache intact.
[[ "$(lipo -archs "$app/Contents/MacOS/filmstudio-core")" == arm64 ]] || {
  echo "Expected an ARM64-only CLI before trimming MotionSwift" >&2
  exit 1
}
python3 - "$src/Info.plist" "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
from pathlib import Path

compiler = Path(sys.argv[2]).parent / "Resources/MotionSwift_MotionCompiler.bundle"
tools = compiler / "Contents/Resources/Resources/Toolchains"
for name in ("esbuild", "typescript-typescript"):
    if not any(tools.glob(f"{name}-darwin-arm64-*.tgz")):
        sys.exit(f"Missing ARM64 {name} in {tools}")
    for archive in tools.glob(f"{name}-darwin-x64-*.tgz"):
        archive.unlink()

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

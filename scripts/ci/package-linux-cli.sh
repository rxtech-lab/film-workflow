#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
arch=${1:?Supply 386, amd64, armv7 or arm64}
version=${2:?Supply the release version}
out=${3:?Supply the archive output directory}
version=${version#v}
if [[ ! "$version" =~ ^[0-9][0-9A-Za-z.+-]*$ ]]; then
  echo "Invalid CLI version: $version" >&2
  exit 2
fi

export CGO_ENABLED=0 GOOS=linux
unset GOARM GO386 GOAMD64 GOARM64
case "$arch" in
  386) export GOARCH=386 GO386=softfloat ;;
  amd64) export GOARCH=amd64 GOAMD64=v1 ;;
  armv7) export GOARCH=arm GOARM=7 ;;
  arm64) export GOARCH=arm64 GOARM64=v8.0 ;;
  *) echo "Unsupported Linux architecture: $arch" >&2; exit 2 ;;
esac

mkdir -p "$out"
out=$(cd "$out" && pwd)
stage=$(mktemp -d "$out/.filmstudio-core-XXXXXX")
trap 'rm -rf "$stage"' EXIT
archive=filmstudio-core-linux-$arch.tar.gz
public_key=$(python3 - "$root/Info.plist" <<'PYKEY'
import base64, plistlib, sys
with open(sys.argv[1], "rb") as file:
    key = plistlib.load(file)["SUPublicEDKey"]
if len(base64.b64decode(key, validate=True)) != 32:
    sys.exit("Invalid CLI update public key")
print(key)
PYKEY
)
go -C "$root/filmstudio-core/linux" build -trimpath -buildvcs=false \
  -ldflags "-s -w -X main.coreVersion=$version -X main.updatePublicKey=$public_key" -o "$stage/filmstudio-core" .
contents=(filmstudio-core)
if [[ "$arch" == amd64 || "$arch" == arm64 ]]; then
  python3 "$root/scripts/ci/stage-linux-motionswift.py" "$arch" "$stage"
  contents+=(MotionSwift)
fi
COPYFILE_DISABLE=1 tar --no-xattrs -C "$stage" -czf "$stage/$archive" "${contents[@]}"
mv -f "$stage/$archive" "$out/$archive"

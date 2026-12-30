#!/usr/bin/env bash
# Sign the exact filename, version and SHA-256 together. The updater checks
# the signature before accepting the version or downloading the archive.
set -euo pipefail
out=${1:?Supply the directory of tested archives}
version=${2:?Supply the release tag}
version=${version#v}
[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || {
  echo "Expected a three-component release version" >&2
  exit 1
}
key=$(plutil -extract SUPublicEDKey raw Info.plist)
manifest=$(mktemp)
trap 'rm -f "$manifest"' EXIT
for arch in 386 amd64 armv7 arm64; do
  name="filmstudio-core-linux-$arch"
  archive="$out/$name.tar.gz"
  test -s "$archive"
  digest=$(shasum -a 256 < "$archive" | awk '{print $1}')
  printf '{"archive":"%s.tar.gz","version":"%s","sha256":"%s"}\n' "$name" "$version" "$digest" > "$manifest"
  signature=$(printf '%s' "${SPARKLE_KEY:?Missing Sparkle key}" | ./bin/sign_update --ed-key-file - -p "$manifest")
  swift - "$key" "$signature" "$manifest" "$out/$name.json" <<'SWIFT'
import CryptoKit
import Foundation
let args = CommandLine.arguments
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[1])!)
let data = try Data(contentsOf: URL(fileURLWithPath: args[3]))
guard let signature = Data(base64Encoded: args[2]), key.isValidSignature(signature, for: data) else { exit(1) }
let envelope = ["payload": data.base64EncodedString(), "signature": args[2]]
try JSONEncoder().encode(envelope).write(to: URL(fileURLWithPath: args[4]), options: .atomic)
SWIFT
done

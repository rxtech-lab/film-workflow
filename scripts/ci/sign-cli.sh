#!/bin/bash
set -euo pipefail
out="${CLI_OUTPUT:-output/cli}"
archive="$out/filmstudio-core-macos-arm64.zip"
info="$out/FilmStudioCore.app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$info")
[[ "$version" == "${RELEASE_VERSION:?Missing release version}" ]]
key=$(plutil -extract SUPublicEDKey raw "$info")
signature=$(printf '%s' "${SPARKLE_KEY:?Missing Sparkle key}" | ./bin/sign_update --ed-key-file - -p "$archive")
# Verify against the actual installed public key before publishing this update.
swift - "$key" "$signature" "$archive" <<'SWIFT'
import CryptoKit
import Foundation
let args = CommandLine.arguments
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: args[1])!)
let data = try Data(contentsOf: URL(fileURLWithPath: args[3]), options: .mappedIfSafe)
guard key.isValidSignature(Data(base64Encoded: args[2])!, for: data) else { exit(1) }
SWIFT
printf '{"version":"%s","signature":"%s"}\n' "$version" "$signature" > "$out/filmstudio-core.json"

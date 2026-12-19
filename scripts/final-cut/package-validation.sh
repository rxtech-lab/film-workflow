#!/bin/bash
# Produce a separate, locally signed prototype from unsigned Release products.
# This is not a distribution archive. Keep production signing and passkeys intact.
set -euo pipefail
if [[ $# != 3 || -z ${SIGNING_CERTIFICATE_NAME:-} ]]; then
    echo "Set SIGNING_CERTIFICATE_NAME and pass the host .app, extension .appex and a new output directory." >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/../.." && pwd)"
out="$3"
app="$out/Film Studio Validation.app"
extension="$app/Contents/PlugIns/FilmStudioFinalCutExtension.appex"
bundle=rxlab.film-workflow.validation
host="$app/Contents/Info.plist"
permissions="$out/Validation.entitlements"
extension_permissions="$root/FilmStudioFinalCutExtension/Workflow.entitlements"
[[ -x "$1/Contents/MacOS/film-workflow" && -x "$2/Contents/MacOS/FilmStudioFinalCutExtension" ]]
mkdir "$out"
ditto "$1" "$app"
ditto "$2" "$extension"

# The prototype must not handle documents, links or updates for the installed app.
plutil -replace CFBundleIdentifier -string "$bundle" "$host"
plutil -replace CFBundleDisplayName -string "Film Studio Validation" "$host"
plutil -replace CFBundleIdentifier -string "$bundle.finalcut" "$extension/Contents/Info.plist"
for key in CFBundleDocumentTypes CFBundleURLTypes UTExportedTypeDeclarations UTImportedTypeDeclarations; do
    plutil -remove "$key" "$host" 2>/dev/null || true
done
plutil -replace SUEnableAutomaticChecks -bool false "$host"
plutil -replace SUAllowsAutomaticUpdates -bool false "$host"

# The separate bundle ID has no passkey provisioning profile. Only the local
# validation copy omits that capability. Leave the host unsandboxed.
cp "$root/film-workflow/film-workflow.entitlements" "$permissions"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.developer.associated-domains' "$permissions"
group="$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' "$extension_permissions")"
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.application-groups array' "$permissions"
/usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups:0 string $group" "$permissions"

seal() {
    codesign --force --options runtime --timestamp=none --sign "$SIGNING_CERTIFICATE_NAME" "$@"
}
sparkle="$app/Contents/Frameworks/Sparkle.framework"
version="$sparkle/Versions/Current"
for helper in Autoupdate Updater.app XPCServices/{Downloader,Installer}.xpc; do
    seal "$version/$helper"
done
seal "$sparkle"
seal --entitlements "$extension_permissions" "$extension"
seal --entitlements "$permissions" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
for product in "$app" "$extension"; do
    codesign -dv "$product" 2>&1 | grep -Fx 'TeamIdentifier=P9KK452K8P'
    codesign -d --entitlements - --xml "$product" 2>/dev/null | grep -F 'P9KK452K8P.rxlab.film-workflow.finalcut'
done
echo "$app"

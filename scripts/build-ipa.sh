#!/usr/bin/env bash
# Make an ad-hoc IPA for local re-signing. No Apple Account, certificate or upload is involved.
# Usage: bash scripts/build-ipa.sh [--share | --prepared]
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)" == Darwin ]] || { echo "Requires macOS and Xcode." >&2; exit 1; }
bash scripts/setup.sh "$@"
variant=standard
if [[ "${1:-}" == "--share" ]]; then variant=share; fi
out="$PWD/.build/$variant"
mkdir -p "$out"
xcodebuild -project PaDesk.xcodeproj -scheme PaDesk -configuration Release -sdk iphoneos \
  -destination 'generic/platform=iOS' -derivedDataPath "$out/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
work="$(mktemp -d "$out/package.XXXXXXXX")"
app="$work/Payload/PaDesk.app"
mkdir -p "$work/Payload"
ditto --norsrc --noextattr "$out/DerivedData/Build/Products/Release-iphoneos/PaDesk.app" "$app"
test -x "$app/PaDesk"
test -x "$app/Frameworks/WebRTC.framework/WebRTC"
for framework in "$app"/Frameworks/*.framework; do
  codesign --force --sign - --timestamp=none "$framework"
done
if [[ "$variant" == share ]]; then
  ext="$app/PlugIns/PaDeskShare.appex"
  test -x "$ext/PaDeskShare"
  # The resolved Xcode setting may be a custom group for this development team.
  plist=/usr/libexec/PlistBuddy
  group="$("$plist" -c 'Print :PaDeskGroup' "$app/Info.plist")"
  extension_group="$("$plist" -c 'Print :PaDeskGroup' "$ext/Info.plist")"
  if [[ ! "$group" =~ ^group\.[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$ || "$group" != "$extension_group" ]]; then
    echo "PaDesk and PaDeskShare require the same valid PADESK_GROUP." >&2
    exit 1
  fi
  cp Config/Sharing.entitlements "$work/groups.plist"
  "$plist" -c "Set :com.apple.security.application-groups:0 $group" "$work/groups.plist"
  plutil -lint "$work/groups.plist"
  codesign --force --sign - --timestamp=none --entitlements "$work/groups.plist" "$ext"
  codesign --force --sign - --timestamp=none --entitlements "$work/groups.plist" "$app"
else
  test ! -e "$app/PlugIns/PaDeskShare.appex"
  codesign --force --sign - --timestamp=none "$app"
fi
codesign --verify --deep --strict "$app"
ipa="$out/PaDesk-$variant.ipa"
ditto -c -k --keepParent --norsrc --noextattr "$work/Payload" "$work/PaDesk.ipa"
unzip -tq "$work/PaDesk.ipa"
mv "$work/PaDesk.ipa" "$ipa"
shasum -a 256 "$ipa"

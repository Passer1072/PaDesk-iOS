#!/usr/bin/env bash
# --prepared uses only the pre-generated standard project and the two bundled archives.
set -euo pipefail
cd "$(dirname "$0")/.."
spec=project.yml
prepared=no
usage() { echo "Usage: bash scripts/setup.sh [--share | --prepared]" >&2; exit 2; }
if (( $# > 1 )); then usage; fi
case "${1:-}" in
  "") ;;
  --share) spec=project-share.yml ;;
  --prepared) prepared=yes ;;
  *) usage ;;
esac
project=PaDesk.xcodeproj/project.pbxproj
scheme=PaDesk.xcodeproj/xcshareddata/xcschemes/PaDesk.xcscheme
workspace=PaDesk.xcodeproj/project.xcworkspace/contents.xcworkspacedata
manifest=.vendor/PaDesk.xcodeproj.sha256
if [[ "$prepared" == yes ]]; then
  for file in "$project" "$scheme" "$workspace" "$manifest" .vendor/sodium.zip .vendor/WebRTC.zip; do
    [[ -s "$file" ]] || { echo "Missing offline build file: $file" >&2; exit 1; }
  done
  # Only check these three known paths, never paths supplied by the manifest.
  current="$(shasum -a 256 "$project" "$scheme" "$workspace")"
  if [[ "$current" != "$(<"$manifest")" ]] ||
     grep -Eq 'PaDeskShare|Sharing\.entitlements|SHARING' "$project" ||
     ! grep -Fq 'PRODUCT_BUNDLE_IDENTIFIER = com.passer1072.PaDesk;' "$project" ||
     ! grep -Fq 'BuildableName = "PaDesk.app"' "$scheme"; then
    echo "Expected the unmodified standard PaDesk project. Extract the offline bundle again." >&2
    exit 1
  fi
else
  command -v xcodegen >/dev/null || { echo "XcodeGen 2.49.1+ is required." >&2; exit 1; }
  mkdir -p .vendor
fi
fetch() {
  local file=".vendor/$1" digest="$2" url="$3"
  if [[ ! -f "$file" ]]; then
    [[ "$prepared" == no ]] || { echo "Missing offline archive: $file" >&2; exit 1; }
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
      --connect-timeout 20 --max-time 600 --retry 2 --output "$file.partial" "$url"
    printf '%s  %s\n' "$digest" "$file.partial" | shasum -a 256 -c -
    mv "$file.partial" "$file"
  fi
  printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c -
}
fetch sodium.zip ea31c1d04db8fc9f96918ccf5607d3539d225d407b7889ef520c5f5467d492bb \
  https://codeload.github.com/jedisct1/swift-sodium/zip/refs/tags/0.11.0
fetch WebRTC.zip 34c3be7fbb40818e1f56215d58998811771692c8324d4583a1237ecc6fbaffa7 \
  https://github.com/stasel/WebRTC/releases/download/159.0.0/WebRTC-M159.xcframework.zip
unzip -oq .vendor/sodium.zip 'swift-sodium-0.11.0/Clibsodium.xcframework/*' -d .vendor
unzip -oq .vendor/WebRTC.zip 'WebRTC.xcframework/*' -d .vendor
for slice in ios-arm64 ios-x86_64_arm64-simulator; do
  rtc=".vendor/WebRTC.xcframework/$slice/WebRTC.framework"
  test -x "$rtc/WebRTC" && test -f "$rtc/Headers/WebRTC.h" && test -f "$rtc/Modules/module.modulemap" ||
    { echo "Incomplete WebRTC framework: $slice" >&2; exit 1; }
done
for slice in ios-arm64_arm64e ios-arm64_arm64e_x86_64-simulator; do
  sodium=".vendor/swift-sodium-0.11.0/Clibsodium.xcframework/$slice"
  test -f "$sodium/libsodium.a" && test -f "$sodium/Headers/Clibsodium/module.modulemap" ||
    { echo "Incomplete Clibsodium framework: $slice" >&2; exit 1; }
done
if [[ "$prepared" == yes ]]; then
  echo "Ready: PaDesk.xcodeproj (standard, offline)"
  exit 0
fi
xcodegen generate --spec "$spec"
if [[ "$spec" == project.yml ]]; then
  shasum -a 256 "$project" "$scheme" "$workspace" > "$manifest"
fi

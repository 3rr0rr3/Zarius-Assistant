#!/usr/bin/env bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")" && pwd)"
destination="${1:-$project_dir/Zarius.ipa}"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/zarius-ipa.XXXXXXXX")"
trap '/bin/rm -r "$scratch"' EXIT

xcodebuild -project "$project_dir/Zarius.xcodeproj" -target Zarius \
  -configuration Release -sdk iphoneos \
  CONFIGURATION_BUILD_DIR="$scratch/products" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
  CODE_SIGN_ENTITLEMENTS= build

app="$scratch/products/Zarius.app"
executable="$app/Zarius"
test -f "$app/Info.plist" && test -x "$executable"
/usr/bin/lipo "$executable" -verify_arch arm64
/usr/bin/plutil -lint "$app/Info.plist"
if /usr/bin/codesign -d "$executable" >/dev/null 2>&1; then
  /usr/bin/codesign --remove-signature "$executable"
fi
if /usr/bin/codesign -d "$executable" >/dev/null 2>&1; then
  printf 'The app executable is still signed.\n' >&2
  exit 1
fi
test ! -e "$app/embedded.mobileprovision"
mkdir "$scratch/Payload"
/usr/bin/ditto "$app" "$scratch/Payload/Zarius.app"
/usr/bin/ditto -c -k --keepParent "$scratch/Payload" "$scratch/Zarius.ipa"
/usr/bin/unzip -t "$scratch/Zarius.ipa"
mkdir -p "$(dirname "$destination")"
cp "$scratch/Zarius.ipa" "$destination"
printf 'Unsigned IPA: %s\n' "$destination"

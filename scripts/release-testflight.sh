#!/bin/zsh
# Release SidecarProbe to TestFlight: archive -> export -> upload.
# Needs ASC_ISSUER_ID (and optionally ASC_KEY_ID, ASC_KEY_PATH) in the environment.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJ="$ROOT/device/ios/SidecarProbe"
WORK="$(mktemp -d)"
KEY_ID="${ASC_KEY_ID:?set ASC_KEY_ID}"
KEY_PATH="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_${KEY_ID}.p8}"
ISSUER="${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"

if [[ -n "${1:-}" ]]; then
  sed -i '' "s/CURRENT_PROJECT_VERSION: .*/CURRENT_PROJECT_VERSION: $1/" "$PROJ/project.yml"
  echo "build number -> $1"
fi

cd "$PROJ"
xcodegen generate

xcodebuild -project SidecarProbe.xcodeproj -scheme SidecarProbe \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$WORK/SidecarProbe.xcarchive" archive \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$KEY_ID" \
  -authenticationKeyIssuerID "$ISSUER" | tail -1

cat > "$WORK/ExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>teamID</key><string>237Q6KHJY6</string>
    <key>signingStyle</key><string>automatic</string>
    <key>uploadSymbols</key><true/>
</dict>
</plist>
PLIST

xcodebuild -exportArchive -archivePath "$WORK/SidecarProbe.xcarchive" \
  -exportPath "$WORK/export" -exportOptionsPlist "$WORK/ExportOptions.plist" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$KEY_ID" \
  -authenticationKeyIssuerID "$ISSUER" | tail -1

xcrun altool --upload-app -f "$WORK/export/SidecarProbe.ipa" -t ios \
  --apiKey "$KEY_ID" --apiIssuer "$ISSUER" | tail -2

rm -rf "$WORK"
echo "uploaded — TestFlight processes it in a few minutes"

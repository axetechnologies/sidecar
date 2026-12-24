#!/bin/zsh
# Install and launch SidecarProbe on the wired iPhone. Needs Developer Mode ON.
set -e
UDID=${1:-00008160-001034211198000A}
cd "$(dirname "$0")/../device/ios/SidecarProbe"
/opt/homebrew/bin/xcodegen generate >/dev/null
xcodebuild -project SidecarProbe.xcodeproj -scheme SidecarProbe \
  -destination "id=$UDID" -allowProvisioningUpdates build 2>&1 | tail -2
APP=$(find ~/Library/Developer/Xcode/DerivedData -path '*SidecarProbe*/Build/Products/*-iphoneos/SidecarProbe.app' | head -1)
xcrun devicectl device install app --device "$UDID" "$APP"
xcrun devicectl device process launch --device "$UDID" ca.axetechnologies.sidecarprobe
echo "probe installed + launched — run scripts/first-bench.sh"

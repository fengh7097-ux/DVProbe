#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Artifacts Build
xcodebuild -version | tee Artifacts/xcode-version.txt
xcrun --sdk iphoneos --show-sdk-version | tee -a Artifacts/xcode-version.txt
if ! command -v xcodegen >/dev/null; then brew install xcodegen; fi
xcodegen generate
xcodebuild -project DVProbe.xcodeproj -scheme DVProbe -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath Build/Device CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' build 2>&1 | tee Artifacts/device-build.log
python3 Scripts/package-ipa.py
# Simulator Keychain needs signed application/access-group entitlements.
# This temporary identity is confined to the simulator build; the device IPA above stays unsigned.
python3 - <<'PY'
import plistlib
identifier='DVPROBETST.org.fengh7097.DVProbe'
with open('Build/Simulator.entitlements','wb') as f:
    plistlib.dump({'application-identifier':identifier,'keychain-access-groups':[identifier]},f)
PY
xcodebuild -project DVProbe.xcodeproj -scheme DVProbe -configuration Debug \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath Build/Simulator ARCHS=arm64 CODE_SIGNING_ALLOWED=YES \
  CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual \
  CODE_SIGN_ENTITLEMENTS="$PWD/Build/Simulator.entitlements" build \
  2>&1 | tee Artifacts/simulator-build.log
python3 Scripts/simulator-smoke.py

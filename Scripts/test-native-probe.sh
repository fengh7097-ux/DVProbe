#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Build Artifacts
compile_probe() {
  xcrun --sdk macosx clang -fobjc-arc -fblocks -Wno-deprecated-declarations \
    -I Sources/Native -I Sources/DOVICore/include \
    Tests/NativeProbeTests.m "$1" Sources/DOVICore/DVProbePolicy.c \
    -framework Foundation -framework AVFoundation -framework VideoToolbox \
    -framework CoreVideo -framework CoreMedia -o "$2"
}
# One-time regression proof when the reviewed parent is present in this shallow checkout.
baseline=d0f8d0f505bbfd52843a7f488eadd5698849a501
if git cat-file -e "$baseline:Sources/Native/DVProbeSupport.m" 2>/dev/null; then
  git show "$baseline:Sources/Native/DVProbeSupport.m" > Build/ProbeBaseline.m
  compile_probe Build/ProbeBaseline.m Build/probe-baseline
  if Build/probe-baseline > Artifacts/native-probe-red.txt 2>&1; then
    echo 'Baseline unexpectedly passed the duplicate-PTS regression' >&2
    exit 1
  fi
  if ! grep -q 'FAIL duplicate PTS must be rejected' Artifacts/native-probe-red.txt; then
    cat Artifacts/native-probe-red.txt
    exit 1
  fi
  cat Artifacts/native-probe-red.txt
fi
compile_probe Sources/Native/DVProbeSupport.m Build/native-probe-tests
Build/native-probe-tests | tee Artifacts/native-probe-tests.txt

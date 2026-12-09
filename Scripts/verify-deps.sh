#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for sdk in iphoneos iphonesimulator; do
  for lib in avformat avcodec avutil dovi; do
    test -s "Vendor/$sdk/lib/lib$lib.a"
    xcrun lipo "Vendor/$sdk/lib/lib$lib.a" -verify_arch arm64
  done
  test -s "Vendor/$sdk/include/libavformat/avformat.h"
  test -s "Vendor/$sdk/include/libavutil/dovi_meta.h"
  test -s "Vendor/$sdk/versions.txt"
done
echo 'Verified both SDKs: four arm64 static libraries, headers and version records.'

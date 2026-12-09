#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
FFMPEG_SHA=ebbe65a1fe9d2bde928c3aff7b9da609fda151df
DOVI_SHA=41dae646193c12de152333ff5dbc33579cb9ef4a
mkdir -p Build/deps Vendor Artifacts
fetch_source() {
  local repository="$1" revision="$2" destination="$3"
  if [[ ! -f "$destination/.source-ready" ]]; then
    mkdir -p "$destination"
    curl --fail --location --retry 2 --connect-timeout 20 --max-time 240 \
      "https://github.com/$repository/archive/$revision.tar.gz" -o "Build/deps/${revision}.tar.gz"
    tar -xzf "Build/deps/${revision}.tar.gz" --strip-components=1 -C "$destination"
    touch "$destination/.source-ready"
  fi
}
fetch_source FFmpeg/FFmpeg "$FFMPEG_SHA" "$ROOT/Build/deps/ffmpeg"
fetch_source quietvoid/dovi_tool "$DOVI_SHA" "$ROOT/Build/deps/dovi"
rustup toolchain install stable --profile minimal --no-self-update
rustup target add --toolchain stable aarch64-apple-ios aarch64-apple-ios-sim
# Build the upstream C API as a static archive; do not change conversion logic.
python3 - <<'PY'
from pathlib import Path
p=Path('Build/deps/dovi/dolby_vision/Cargo.toml')
s=p.read_text()
if 'crate-type = ["staticlib"]' not in s:
    p.write_text(s.replace('[lib]\n','[lib]\ncrate-type = ["staticlib"]\n',1))
PY
for sdk in iphoneos iphonesimulator; do
  prefix="$ROOT/Vendor/$sdk"
  mkdir -p "$prefix/lib" "$prefix/include" "$prefix/licenses"
  sdkpath="$(xcrun --sdk "$sdk" --show-sdk-path)"
  if [[ "$sdk" == iphoneos ]]; then
    target=arm64-apple-ios17.0
    rust_target=aarch64-apple-ios
  else
    target=arm64-apple-ios17.0-simulator
    rust_target=aarch64-apple-ios-sim
  fi
  if [[ ! -f "$prefix/lib/libavformat.a" ]]; then
    mkdir -p "Build/deps/ffmpeg-$sdk"
    (
      cd "Build/deps/ffmpeg-$sdk"
      "$ROOT/Build/deps/ffmpeg/configure" \
        --prefix="$prefix" --enable-cross-compile --target-os=darwin --arch=aarch64 \
        --cc="$(xcrun --sdk "$sdk" -f clang)" --sysroot="$sdkpath" \
        --extra-cflags="-target $target -isysroot $sdkpath -fPIC" \
        --extra-ldflags="-target $target -isysroot $sdkpath" \
        --disable-everything --disable-autodetect --disable-programs --disable-doc \
        --disable-debug --disable-shared --enable-static --enable-pic --enable-small \
        --disable-avdevice --disable-avfilter --disable-swscale --disable-swresample \
        --enable-avformat --enable-avcodec --enable-avutil --enable-network \
        --enable-protocol=file,http,https,tcp,tls --enable-securetransport --enable-zlib \
        --enable-demuxer=mov,matroska --enable-parser=hevc
      make -j 3
      make install
      cp ffbuild/config.mak "$prefix/licenses/ffmpeg-config.mak"
    )
  fi
  if [[ ! -f "$prefix/lib/libdovi.a" ]]; then
    IPHONEOS_DEPLOYMENT_TARGET=17.0 RUSTFLAGS='-C panic=abort' cargo +stable build \
      --manifest-path "$ROOT/Build/deps/dovi/dolby_vision/Cargo.toml" \
      --target-dir "$ROOT/Build/deps/dovi/target" \
      --target "$rust_target" --release --features capi --lib
    cp "$ROOT/Build/deps/dovi/target/$rust_target/release/libdolby_vision.a" "$prefix/lib/libdovi.a"
  fi
  cp Build/deps/ffmpeg/COPYING.LGPLv2.1 "$prefix/licenses/FFmpeg-LGPL-2.1.txt"
  cp Build/deps/dovi/LICENSE "$prefix/licenses/libdovi-MIT.txt"
  printf 'FFmpeg=%s\nlibdovi=%s\nsdk=%s\n' "$FFMPEG_SHA" "$DOVI_SHA" "$sdk" > "$prefix/versions.txt"
done
bash Scripts/verify-deps.sh

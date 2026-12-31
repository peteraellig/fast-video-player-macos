#!/bin/bash
# FFmpeg 8.1.3 for the FastVideo Media Player on macOS: LGPL, all of FFmpeg's own decoders and demuxers,
# VideoToolbox for decoding on the media engine, bwdif as deinterlacer. No network, no external libraries.
# AV1: only through VideoToolbox (M3 and newer), dav1d is not built in yet.
set -euo pipefail
VER=8.1.3
SHA=7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-$HOME/Library/Caches/FastVideoMediaPlayerBuild}"
OLD="$HOME/Library/Caches/FastVideoSenderBuild/ffmpeg-$VER.tar.xz"
MIN="${MIN:-13.0}"
mkdir -p "$WORK"; cd "$WORK"
if [ ! -f "ffmpeg-$VER.tar.xz" ]; then
	if [ -f "$OLD" ]; then cp "$OLD" .; else curl -fL -o "ffmpeg-$VER.tar.xz" "https://ffmpeg.org/releases/ffmpeg-$VER.tar.xz"; fi
fi
echo "$SHA  ffmpeg-$VER.tar.xz" | shasum -a 256 -c -
[ -d "ffmpeg-$VER" ] || tar xf "ffmpeg-$VER.tar.xz"
rm -rf build install; mkdir build; cd build
"../ffmpeg-$VER/configure" --prefix="$WORK/install" --install-name-dir=@rpath --arch=arm64 --cc=clang \
	--extra-cflags="-arch arm64 -mmacosx-version-min=$MIN" --extra-ldflags="-arch arm64 -mmacosx-version-min=$MIN" \
	--enable-shared --disable-static --disable-programs --disable-doc --disable-debug --disable-network \
	--disable-autodetect --enable-pthreads --enable-zlib --enable-videotoolbox --enable-audiotoolbox \
	--disable-avdevice --disable-encoders --disable-muxers --disable-filters \
	--enable-filter=buffer,buffersink,bwdif,format,null,scale
make -j"$(sysctl -n hw.ncpu)"
make install
OUT="$HERE/ffmpeg-macos"
rm -rf "$OUT"; mkdir -p "$OUT/lib"
cp -a "$WORK"/install/lib/*.dylib "$OUT/lib/"
cp -R "$WORK/install/include" "$OUT/include"
cp "$WORK/ffmpeg-$VER/COPYING.LGPLv2.1" "$OUT/"
echo "FFmpeg $VER for macOS (arm64, $MIN+), LGPL, source sha256 $SHA, built by third_party/build-ffmpeg-macos.sh" > "$OUT/README.txt"

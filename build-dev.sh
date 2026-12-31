#!/bin/sh
# Development build: bin/run/fastvideo-media-player with its libraries next to it. The app: build-app.sh.
set -eu
cd "$(dirname "$0")"
export PATH="$HOME/.dotnet:$PATH" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
native/build.sh
dotnet build -c Release -o bin/run -v quiet
cp bin/libfvmac.dylib third_party/omt/*.dylib bin/run/
for l in avcodec.62 avformat.62 avfilter.11 avutil.60 swscale.9 swresample.6; do cp "third_party/ffmpeg-macos/lib/lib$l.dylib" bin/run/; done

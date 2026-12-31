#!/bin/sh
# Builds bin/libfvmac.dylib, the native macOS side of the player (window, Metal, CoreAudio, DeckLink).
# SDI needs the Blackmagic DeckLink SDK (free, not part of this project): DECKLINK_SDK=<SDK>/Mac/include, else the newest one in ~/code.
set -eu
cd "$(dirname "$0")"
MACOS_MIN=${MACOS_MIN:-14.0}
ARCH=${ARCH:-arm64}
if [ -z "${DECKLINK_SDK:-}" ]; then
	for d in "$HOME/code/Blackmagic DeckLink SDK "*; do [ -f "$d/Mac/include/DeckLinkAPI.h" ] && DECKLINK_SDK="$d/Mac/include"; done
fi
mkdir -p ../bin
sdi=""
if [ -n "${DECKLINK_SDK:-}" ]; then
	cache="$HOME/Library/Caches/FastVideoMediaPlayerBuild"; mkdir -p "$cache"
	ln -sfn "$DECKLINK_SDK" "$cache/decklink-include"
	sdi="-DSDI_DECKLINK -I$cache/decklink-include $cache/decklink-include/DeckLinkAPIDispatch.cpp"
else
	echo "note: no DeckLink SDK, built without SDI" >&2
fi
# shellcheck disable=SC2086
clang++ -arch "$ARCH" -mmacosx-version-min="$MACOS_MIN" -std=c++20 -O2 -fobjc-arc -fvisibility=hidden -Wall -Wno-deprecated-declarations -Wno-unused-function \
	-dynamiclib -install_name @rpath/libfvmac.dylib app.mm image.mm audio.mm convert.mm hdmi.mm sdi.mm $sdi -o ../bin/libfvmac.dylib \
	-framework Cocoa -framework WebKit -framework Metal -framework QuartzCore -framework CoreVideo -framework CoreAudio -framework AudioToolbox \
	-framework ImageIO -framework UniformTypeIdentifiers -framework CoreFoundation
echo "built bin/libfvmac.dylib"

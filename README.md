# FastVideo Media Player for macOS

Also available as a **[Windows version](https://github.com/peteraellig/fast-video-player)**.

Play individual clips or run a cue list with video up to UHD. Send video and audio over **NDI**, **OMT**, **HDMI** or **SDI** (Blackmagic DeckLink / UltraStudio) and monitor audio locally. To receive live sources, use [FastVideo OMT Player](https://github.com/peteraellig/OMT-NDI-Player-macos).

## Download

**[Download FastVideo Media Player 0.1.0.77 for macOS (.dmg)](https://github.com/peteraellig/fast-video-player-macos/releases/download/v0.1.0.77/FastVideo-Media-Player-0.1.0.77-macOS.dmg)**

Apple silicon &middot; macOS 14 or later &middot; [Release notes](https://github.com/peteraellig/fast-video-player-macos/releases/tag/v0.1.0.77) &middot; [SHA-256 checksum](https://github.com/peteraellig/fast-video-player-macos/releases/download/v0.1.0.77/FastVideo-Media-Player-0.1.0.77-macOS.dmg.sha256)

![FastVideo Media Player for macOS with a two-clip playlist and a cued video in the output preview](screenshot.png)

## Installation

1. Open `FastVideo-Media-Player-0.1.0.77-macOS.dmg` and drag **FastVideo Media Player** to **Applications**.
2. Eject the disk image and launch the app from **Applications**. Allow local network access when macOS asks.
3. For NDI, install [NDI Tools](https://ndi.video/tools/) on the Mac. OMT works without it. For SDI, install Blackmagic Desktop Video and connect a compatible DeckLink or UltraStudio device.

To check the download, save the DMG and its checksum in the same folder and run this command there in Terminal.

```sh
shasum -a 256 -c FastVideo-Media-Player-0.1.0.77-macOS.dmg.sha256
```

## Getting started

Drag clips from Finder into the playlist or click **Add media**. Select an output in **Settings**, cue a clip and press **Play**. The Mac and Windows versions share the same `.cuelist` format and HTTP controls.

## Features

- **UHD playback and scaling.** VideoToolbox decodes H.264, HEVC, ProRes and VP9 on supported hardware. Metal scales the picture. AV1 requires an M3 or newer chip. Interlaced files use CPU decoding.
- **Cue list.** Save playlists as `.cuelist` files. Reorder clips by dragging them, using the Up and Down buttons, or pressing Option + arrow keys.
- **First frame ready.** When playback is stopped, the selected clip's first frame appears on all outputs.
- **End actions per clip.** Choose Hold last, Black, Cut next, Fade next, Loop or Loop fade, Jump or Jump fade. The playlist stores the fade time (100-1000 ms). With Jump, you can loop parts of or the entire playlist indefinitely.
- **Seamless transitions.** Two playback decks let the next clip preroll while the current clip plays.
- **Countdown.** Use the **Last 10 s** button to jump to the final 10 seconds (rehearsal mode). An on-screen countdown shows the time remaining.
- **Audio choice per clip.** Send all channels of the file (up to 16), select a stereo pair, play any single channel in mono on output channels 1+2, or mute the clip. Single-channel selection is useful for files with one language per track.
- **Multichannel output.** OMT, NDI and SDI carry 2, 8 or 16 audio channels (Settings, "Audio out"). SDI depends on the card.
- **Audio level meters.** See the level of every channel in the file.
- **Shortcuts.** Press Space to play, Esc to stop, P to pause and L to jump to the last ten seconds. Backspace removes the selected cue.
- **Updates.** The player checks for updates at startup. If you choose to download an update, Finder opens the disk image. Drag the new app to Applications to replace the old version.

## Remote control

HTTP control is off by default. In **Remote control**, enable access for this Mac or the local network. You can restrict access to specific IP addresses. The default port is **8095**.

| URL on this Mac | Action |
| --- | --- |
| `http://127.0.0.1:8095/api/go` | Play the next cue |
| `http://127.0.0.1:8095/api/cue/3/play` | Play cue 3 |
| `http://127.0.0.1:8095/api/state` | Read the current state |

For Companion, vMix or Stream Deck on another device, replace `127.0.0.1` with the Mac's address. Open `/api` or **Help** for the full command list.

## Supported files

| Media | Formats |
| --- | --- |
| Video containers | `.mp4`, `.mov`, `.m4v`, `.mkv`, `.mxf`, `.avi`, `.wmv`, `.webm`, `.mpg`, `.mpeg`, `.ts`, `.m2ts`, `.mts`, `.flv` |
| Audio-only files | `.mp3`, `.wav`, `.aac`, `.m4a`, `.flac` |
| Video codecs via FFmpeg | H.264, H.265/HEVC, MPEG-2 (including XDCAM in MXF), ProRes, DNxHD/DNxHR, MJPEG, DV, VP8/VP9, AV1 (M3 or newer), WMV/VC-1 |
| vMix recordings | VMX1 video, decoded with libvmx |
| Audio codecs | PCM, AAC, MP3, AC-3, FLAC, Opus |
| Still Images | JPG, JPEG, PNG, BMP, GIF (only first image), TIFF / TIF |

FFmpeg reads all audio tracks together, in the file's own channel order (other sample rates than 48 kHz are converted). Interlaced files are deinterlaced.

The player checks each file when you add it. Codec support depends on the file and the Mac. Settings, cue lists and thumbnails are stored in `~/Library/Application Support/FastVideo Media Player`.

## Build from source

Install the .NET 10 SDK and Xcode Command Line Tools. For SDI, set `DECKLINK_SDK` to the DeckLink SDK's `Mac/include` directory.

```sh
./third_party/build-ffmpeg-macos.sh   # Build FFmpeg once
./build-dev.sh                       # Development build in bin/run/
./build-app.sh --dmg                 # App and disk image in dist/
```

## License

[BSD Zero Clause License](LICENSE) &middot; [Third-party notices](mac/THIRD-PARTY-NOTICES.txt)

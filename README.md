# FastVideo Media Player for macOS

Also available as a **[Windows version](https://github.com/peteraellig/fast-video-player)**.

**Version 0.1.0.77** &middot; Apple silicon &middot; macOS 14 or later

A playout tool for single clips or a cue list, sending over **OMT** or **NDI**, **HDMI**
(second monitor, full screen) and **SDI** (Blackmagic DeckLink / UltraStudio), with local listening. Both platforms share the same playlists (`.cuelist`) and the same HTTP remote control.

![FastVideo Media Player for macOS with a two-clip playlist and a cued video in the output preview](screenshot.png)

Needs a Mac with Apple silicon and macOS 14 or newer. NDI needs NDI Tools (https://ndi.video), SDI needs Blackmagic Desktop Video.

## What is different from Windows

- H.264, HEVC, ProRes, VP9 (and AV1 from M3 / M4 on) are decoded by VideoToolbox, pictures are scaled with Metal. Everything else, and all
  interlaced files, run on the CPU like on Windows. AV1 on M1 / M2 is "not supported": there is no software AV1 decoder in the FFmpeg build.
- Shortcuts work with Cmd as well as Ctrl; Backspace removes the chosen cue like Del.
- No firewall button: macOS asks by itself. At the first start macOS asks for the local network: **Allow**, else no receiver finds the player.
- Update: the new version opens in the Finder as a disk image, drag it to Applications.
- Data: `~/Library/Application Support/FastVideo Media Player` (cue list, settings, thumbnails, `cueplayer.log`).

## Building

    third_party/build-ffmpeg-macos.sh     once: FFmpeg (LGPL)
    ./build-dev.sh                        bin/run/fastvideo-media-player
    ./build-app.sh                        dist/FastVideo Media Player.app (more: head of the file)

Needs the .NET SDK 10 (`~/.dotnet` or in PATH), the Xcode command line tools and, for SDI, the DeckLink SDK in `~/code`.

## License

[BSD Zero Clause License](LICENSE) &middot; [Third-party notices](mac/THIRD-PARTY-NOTICES.txt)

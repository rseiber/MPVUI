# MPVUI

A Swift video player for SwiftUI and [Android](Android/README.md) Compose, backed by mpv.

## This branch

This branch (`lgpl`) of a fork of MPVUI 0.11.0, changed in December 2026, builds
the player library, Libmpv, under the GNU Lesser General Public License version 3:
mpv and FFmpeg are built without their GPL parts, and the Samba client is left out.
libbluray and the AVS3 decoder are left out too: a Blu-ray folder opens as its single
clips, `bd://` addresses are refused, and AVS3 video does not play.
FFmpeg's https runs on Apple's own TLS, so the player checks a server's certificate
against the device's trusted issuers when `tls-verify` is on. Only iOS and the iOS
simulator are built. Every part's notice is in `Build/THIRD_PARTY_NOTICES.txt` and,
with mpv's and FFmpeg's own, in `SOURCE_NOTICES.txt` inside the framework. Each
release says in `SOURCES.md` where the source of every part is, and carries a
source bundle.

The branch also changes how the player plays. FFmpeg 9.0.3, FreeType 2.15.0 and Little
CMS 2.20 are newer than in MPVUI 0.11.0. These patches are added, each listed with its
purpose in [Patches](Build/PATCHES.md); since release `0.11.0-lgpl.4`, 0038 has changed and
0039 and 0040 are new:

- **Speed.** The Apple audio and picture outputs play a change of speed themselves, so
  playback goes on without a refill: mpv patches 0034 for PCM sound from 0.25 to 4, 0035
  for AC-3 and E-AC-3 from 0.5 to 2, 0037 for the picture, 0038 for the clocks and 0040 so
  that the clock of AC-3 and E-AC-3 never goes back.
- **Dolby sound at a high bit rate.** AC-3 and E-AC-3 start without falling back to PCM:
  mpv patch 0039.
- **Mute.** The Apple PCM output mutes its renderer, so a mute is heard at once: mpv
  patch 0036.
- **Subtitles.** Subtitles drawn over video without a color space get the same sRGB
  default as the picture: mpv patch 0032. The option `image-subs-top-shift`, 0 by default,
  moves image subtitles in the upper half of the picture down: mpv patch 0033.
- **Faulty files.** FFmpeg patches 0017 and 0018 fix the HEVC decoder on faulty streams,
  and 0019 bounds the encryption boxes of an MP4 file. libass patches 0001 and 0002 stop
  a font's memory from being freed twice.

Four files in `Sources/MPVCore` differ from upstream's, so that an app can read the mute
of the PCM renderer as `MPVAudioStatus.isOutputMuted`: `Models/MPVAudioStatus.swift`,
`Parsing/MPVAudioStatusParser.swift`, `Session/MPVEngine+Commands.swift` and
`Session/MPVEngine+Diagnostics.swift`. The other Swift sources of the player are
upstream's.

## Usage

```swift
import MPVUI
import SwiftUI

struct MyVideoPlayer: View {

    @State
    private var player = MPVPlayer()

    let url: URL

    var body: some View {
        MPVVideoPlayer(player: player)
            .task(id: url) { player.load(url) }
    }
}
```

## Development

- [Architecture](Documentation/ARCHITECTURE.md): shared core, platform integration, and build diagrams.
- [Building](Build/BUILD.md): native libraries, local artifact selection, and release candidates.
- [Patches](Build/PATCHES.md): native changes and their purposes.
- [Rendering](Build/RENDERING.md): video output, high dynamic range, and subtitles.
- [Testing](Documentation/TESTING.md): shared core, platform integration, and consumer checks.

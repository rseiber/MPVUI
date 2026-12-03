# MPVUI

A Swift video player for SwiftUI and [Android](Android/README.md) Compose, backed by mpv.

## This branch

This branch (`lgpl`) of a fork of MPVUI 0.11.0, changed in December 2026, builds
the player library, Libmpv, under the GNU Lesser General Public License version 3:
mpv and FFmpeg are built without their GPL parts, and the Samba client is left out.
FFmpeg's https runs on Apple's own TLS, so the player checks a server's certificate
against the device's trusted issuers when `tls-verify` is on. Only iOS and the iOS
simulator are built. Every part's notice is in `Build/THIRD_PARTY_NOTICES.txt` and,
with mpv's and FFmpeg's own, in `SOURCE_NOTICES.txt` inside the framework. Each
release says in `SOURCES.md` where the source of every part is, and carries a
source bundle.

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

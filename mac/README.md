# Hinds TV for Mac

The same player for a MacBook: your MAC portal (or M3U playlist / stream link), live TV with
now/next, VOD with resume, and radio. Native SwiftUI, with playback by the Mac's own AVPlayer.
No third-party code.

## Install

1. Download **HindsTV-mac.dmg** from the latest **Hinds TV for Mac** release on GitHub
   (Releases → the `mac-0.1.x` pre-release).
2. Open it and drag **Hinds TV** to **Applications**.
3. First open only: the app isn't notarised by Apple, so macOS blocks it the first time.
   Open it once, then go to **System Settings → Privacy & Security**, scroll down and click
   **Open Anyway** (on macOS 13–14 you can instead right-click the app → Open).
   Or in Terminal: `xattr -dr com.apple.quarantine "/Applications/Hinds TV.app"`.

Runs on macOS 13 Ventura or later, Apple Silicon and Intel.

## Sign in

Choose **MAC portal** and enter the portal URL and the MAC address registered with your provider,
or **Playlist or link** for an M3U playlist (with an optional XMLTV guide). The details are kept on
this Mac only (Settings → Account, ⌘,). Providers allow one stream per account, so playing on the Mac
stops the TV's stream and vice versa.

## Keys

| Key | Does |
| --- | --- |
| ⌘↑ / ⌘↓ | Channel up / down (within the selected group) |
| ⌘⌫ | Previous channel |
| ⌘P | Play / pause |
| ⌘. | Stop |
| ⌘← / ⌘→ | Back / forward 30 s (videos) |
| ⌘D | Add to / remove from Favourites |
| ⌘R | Refresh channels and guide |
| ⌘1 / ⌘2 / ⌘3 | Live TV / VOD / Radio |
| ⇧⌘F or double-click | Player only (hide the lists); ⌃⌘F full screen |

In player-only mode the arrow keys work like the TV remote: ↑/↓ change channel, ← previous
channel, space pauses, Return or Esc brings the lists back. In videos ←/→ skip 10 s, ↑/↓ 30 s.

## How playback works

Most IPTV providers send live TV as a raw MPEG-TS stream, which AVPlayer only plays inside HLS.
`TSRelay` reads the provider's stream (one connection, as the TV app does) and `TSSegmenter` cuts
it into short HLS segments at keyframes; `LocalHLSServer` serves them on `127.0.0.1` to AVPlayer.
HLS, MP4 and radio streams go to AVPlayer directly.

Known limits:
- **MP2 audio** (common on some DVB channels) isn't supported by AVPlayer: such a channel may
  play without sound or not at all. The TV app has its own decoder for it.
- **MKV/AVI videos** can't be played by AVPlayer.
- `do_auth` (username/password portals) isn't supported, as on the TV.

## Build

On a Mac with Xcode 15 or later:

```bash
cd mac
swift test                          # HindsCore unit tests
swift run HindsTV                   # run from source
scripts/package.sh 0.1.0 1          # dist/Hinds TV.app, HindsTV-mac.dmg, HindsTV-mac.zip
```

CI (`.github/workflows/mac.yml`) runs the tests and builds the disk image on every push that
touches `mac/`; on `main` it publishes a `mac-0.1.<run>` pre-release (never "latest", which the
Fire TV app's self-update reads).

## Layout

```
Sources/HindsCore/   Foundation only, unit-tested
  StalkerClient.swift  portal client (same protocol as the TV app's, docs/RESEARCH.md §6)
  Sources.swift        MediaSource: StalkerSource, PlaylistSource
  M3UParser.swift      M3U + live/video/radio split;  XMLTV.swift  guide + gzip
  TSSegmenter.swift    MPEG-TS → HLS segments;  TSRelay.swift  provider stream + local server
  Diagnostics.swift    redacted in-memory log (Settings → Diagnostics)
Sources/HindsTV/     SwiftUI app: AppModel, PlayerController, views
Tests/HindsCoreTests/
```

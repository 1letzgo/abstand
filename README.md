# abstand

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

I’ve been hacking on this as a side project for a few months now and thought it might be useful to someone outside my family.

**abstand** is a native **iOS/iPadOS** app for [Audiobookshelf](https://www.audiobookshelf.org/), with a parallel **Android** port in the same repo. It’s a hobby build, not a polished product — I use it on my own server and keep improving it when I have time.

## What I wanted that wasn’t quite there for me

- **Audiobooks and podcasts in one app** — you can use **two libraries at once** (e.g. one book library + one podcast library) without juggling separate clients or workflows
- **Fully open source** — code is on GitHub, no paywall, no subscription, no “pro” tier (there’s an optional tip jar in Settings, it unlocks nothing)
- **Actually free** — build and run it yourself, or grab a build

Playback, downloads, progress sync, offline listening, and basic server admin (podcast subscribe/RSS, etc.) are in there. It’s still evolving and definitely not as polished as the other Apps.

## Screenshots

Taken on the public Audiobookshelf demo server (LibriVox content).

| Home | Audiobooks | Book | Player | Podcasts |
|---|---|---|---|---|
| <img src="screenshots/home.png" width="160" alt="Home with Continue listening and Your Listening"> | <img src="screenshots/audiobooks.png" width="160" alt="Audiobooks library"> | <img src="screenshots/detail.png" width="160" alt="Book detail"> | <img src="screenshots/player.png" width="160" alt="Player"> | <img src="screenshots/podcasts.png" width="160" alt="Podcasts with new episodes"> |

## What’s in there (1.8.1)

- **Player** — sleep timer (minutes or by chapter), playback speed and equalizer as panels, bookmarks, chapters, CarPlay
- **Sleep timer Live Activity** — the running timer shows up on the Lock Screen and in the Dynamic Island, with “+5 min” and “Cancel” buttons
- **Home** — continue listening, shelves, and a “Your Listening” card (bars for the week plus a 4-week heatmap); you can switch it off or reorder it under Settings → Appearance → Home
- **Stats** — level, timeline, top 10 and sessions, in the Settings tab
- **eBooks** — EPUB and PDF reader (Readium) in its own tab; if a book has both ebook and audio you can jump from the reading position to the audio position and back
- **Teleprompter** — on-device transcript of what’s being spoken, shown in the player; scroll freely, tap a word to jump there, touch and hold to look it up or translate it. Uses subtitle files (.vtt, .srt, .lrc) next to the audio if there are any; otherwise it needs Apple’s `SpeechTranscriber`, which doesn’t run in the Simulator. Finished transcripts can optionally be saved next to the audiobook as a subtitle file, so your other devices don’t have to prepare them again (off by default, needs upload and update permission)
- **Podcasts** — search and charts, subscribe, per-show auto-download schedule, download single feed episodes to the server
- **Downloads / offline** — auto download on Wi‑Fi, remove when finished, offline mode that works from the local copy
- **Server admin** — users, libraries, metadata edit/match, chapter editor, M4B converter
- **Accounts & servers** — multiple accounts, per-server custom HTTP headers, self-signed certificates for servers on the local network
- **Look** — the “Paper” theme in light and dark, with a configurable accent color

## Requirements

- **iOS / iPadOS 26.2** or newer (some of the APIs I use only exist there)
- **Audiobookshelf 2.26 or newer** recommended — the app logs in with the new access/refresh tokens and renews them on its own. Sessions with the old token keep working until the next login
- **Android 8.0** (API 26) or newer for the Android app

## Links
- **App Store:** https://apps.apple.com/app/abstand/id6758288688
- **TestFlight:** https://testflight.apple.com/join/ebs5RRG9
- **Android (APK):** https://github.com/1letzgo/abstand/releases

## Build it yourself

Plain Xcode project, one scheme, dependencies via Swift Package Manager — no workspace, no CocoaPods. There are no tests or linters; a successful build plus a manual run is the QA.

```bash
xcodebuild -project abstand.xcodeproj -scheme abstand -destination 'platform=iOS Simulator,name=iPhone 17' build
```

Use a simulator name you actually have installed (`xcrun simctl list devices available | grep iPhone`). You need an Xcode with the iOS 26.2 SDK.

## Android

The Android app lives in [`android/`](android/) — a Kotlin/Compose port that mirrors the iOS code file by file and talks to the same server. Same features where it makes sense (Android Auto instead of CarPlay, Vosk for the on-device transcript), but the UI follows Material 3 and I try out layout ideas there first, so it doesn’t look identical.

Builds are published as GitHub releases with the tag `abstand-android-<versionCode>` (one signed `.apk` each); the app checks those releases and can update itself. Build instructions and details: [`android/README.md`](android/README.md).

If you run ABS with separate book and podcast libraries, I’d love feedback — especially what’s missing compared to the web app or other mobile clients.

## License

MIT — see [LICENSE](LICENSE).

## Dependencies
- [Readium Swift Toolkit](https://github.com/readium/swift-toolkit) - EPUB and PDF ebook reader

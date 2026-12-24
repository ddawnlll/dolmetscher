# Dolmetscher for macOS (native)

A native Swift/SwiftUI menu-bar port of the Windows Dolmetscher app. It captures **Discord's audio output only** with CoreAudio process taps, transcribes spoken audio, and shows a live translation in a topmost, click-through overlay. The default language pair is **German → Turkish**, and both source and target languages can be changed in Settings.

The original Windows WPF project at the repository root is left intact. This macOS app lives entirely under `macos/` and has no .NET runtime dependency.

## Requirements

- macOS 14.2 or newer (CoreAudio process taps)
- Apple silicon or Intel Mac
- Swift 6.3 Command Line Tools (no full Xcode or `xcodebuild` required)
- Internet access for the selected STT and translation providers
- Discord desktop app with audio playing for live capture

## Build

From `macos/`:

```bash
./scripts/build-app.sh
```

This runs `swift build -c release --product Dolmetscher`, creates `macos/build/Dolmetscher.app`, copies `Info.plist`, and ad-hoc signs the bundle with `Dolmetscher.entitlements`.

Run the app:

```bash
open build/Dolmetscher.app
```

You can also launch the bundle executable directly for CLI modes:

```bash
./build/Dolmetscher.app/Contents/MacOS/Dolmetscher
```

## Permissions

The first time capture starts, macOS should request audio-capture (System Audio Recording) permission because `Info.plist` includes `NSAudioCaptureUsageDescription`.

If capture reports `permissionDenied` or `Audio capture permission was denied`:

1. Open **System Settings → Privacy & Security → Screen & System Audio Recording** (the exact pane name varies slightly by macOS version).
2. Enable **Dolmetscher**.
3. Restart the app if macOS asks, then choose **Start** from the menu-bar icon.

If permission is denied, the app stays open and shows the error in the overlay and a menu-bar state of `error`; it does not fall back to microphone capture. Click **Start** again after granting permission. Audio capture is implemented with CoreAudio process taps targeting only the running Discord process tree (`Discord`, `Discord PTB`, `Discord Canary`, `Discord Development` and their helper processes).

## Usage

Dolmetscher appears in both the Dock and the macOS menu bar. Click the menu-bar waveform icon (or the Dock icon) for controls; the status icon and tooltip change with pipeline state:

| State | Color |
| --- | --- |
| Idle | Slate gray |
| Monitoring Discord / waiting for speech | Sky blue |
| Connecting / reconnecting / waiting for Discord | Amber |
| Transmitting speech to STT | Green |
| Paused | Soft blue |
| Error / session limit reached | Red |

Menu actions:

- **Start / Resume** (`⌥S`) — begin or resume monitor/transcription
- **Pause** (`⌥S`) — stop capture/session while keeping the app open
- **Stop** — stop and clear the subtitles
- **Show Overlay** (`⌥T`) — toggle overlay visibility
- **Unlock Move / Resize** (`⌥⇧T`) — toggle click-through lock; when unlocked, drag the overlay background to move and drag edges to resize (clicking it also focuses the app). You can also hold **Option (⌥)** while locked to temporarily drag/resize the overlay without unlocking it permanently.
- **Settings...** — configure credentials, providers, overlay, and session limit
- **Exit**

The overlay is topmost and click-through while locked. It shows the source-language transcript first and the translated text underneath. Speech gating keeps STT idle while Discord is silent; it uses 4 chunks (400 ms) of pre-roll and returns to standby after 12 seconds of continuous silence. Hold **Option (⌥)** to temporarily move/resize the locked overlay, or unlock it with `⌥⇧T` / the menu-bar menu; the unlocked overlay accepts clicks and focuses the app so it can be dragged and resized.

### Languages

Settings has separate **Source Language (spoken)** and **Target Language (overlay)** pickers. The default is **German (de) → Turkish (tr)**. Supported choices are German, English, Turkish, Spanish, French, Italian, Portuguese, Dutch, Polish, Russian, Ukrainian, Arabic, Japanese, Korean, and Chinese.

Language handling is explicit rather than auto-detected: the selected source language is sent to the STT provider (Deepgram, Groq Cloud, or ElevenLabs), and the selected source/target pair is sent to the translation provider and used as the translation-cache key. Deepgram's automatic multilingual `multi` mode and response-based language guessing are not used. Changing either language in Settings restarts an active pipeline so the new pair applies immediately.

### Providers and credentials

Credentials are stored **only in macOS Keychain** as generic passwords (service `com.ddawnlll.dolmetscher.macos`, account = `Dolmetscher:<Name>`). They are never written to settings or logs.

Supported providers:

- STT: **Deepgram** (`nova-3`), **Groq Cloud** (`whisper-large-v3-turbo`, free tier), **ElevenLabs** (`scribe_v3_live`)
- Translation: **Google Fast** (free, falls back to MyMemory on failure/rate limit), **MyMemory** (optional email), **Google Cloud Translation**, **DeepL**, **OpenAI** (`gpt-4o-mini` default)

Non-secret settings are saved to:

```
~/Library/Application Support/Dolmetscher/settings.json
```

Optional CLI helper for seeding a credential from a file (useful for scripted setup):

```bash
./build/Dolmetscher.app/Contents/MacOS/Dolmetscher --import-key-from-file /path/to/key.txt Dolmetscher:Deepgram
```

If the target is omitted, `Dolmetscher:ElevenLabs` is used. Other accepted values include `Dolmetscher:Groq`, `Dolmetscher:GoogleTranslate`, `Dolmetscher:DeepL`, and `Dolmetscher:OpenAI`.

### Session spending cap

Settings include an estimated session spending limit (default US$1.00) and an STT hourly rate field. Streamed STT seconds are multiplied by the hourly rate; Google Cloud, DeepL, and OpenAI character estimates are added when translations complete. Reaching the cap stops the pipeline and shows `Session limit reached` in the overlay/menu bar. These are estimates, not provider invoices.

## Verification

The package includes an end-to-end fixture/mock test (`german_sample.pcm` + mock STT and translation providers) and unit tests for settings persistence (including language defaults and custom pairs), real macOS Keychain round-trip behavior, budget/rate tracking, Discord process selection, CoreAudio error/permission handling, PCM conversion/gating, provider request/response parsing, fallback behavior, configured-language propagation through the pipeline, and pipeline lifecycle.

> Note: the Command Line Tools toolchain ships Swift Testing but not a discoverable XCTest framework. `macos/Sources/Testing` is a tiny local test harness target so plain `swift test` runs all tests with the installed CLT toolchain and no extra flags.

Run the automated checks:

```bash
cd macos
swift test
./scripts/build-app.sh
./build/Dolmetscher.app/Contents/MacOS/Dolmetscher --self-test build/reports/selftest.txt
./build/Dolmetscher.app/Contents/MacOS/Dolmetscher --smoke-check build/reports/smoke.txt
```

Or run all of the above in one command:

```bash
./scripts/verify.sh
```

Expected highlights:

- `swift test`: all tests pass (`Executed 52 tests, 52 passed, 0 failed`)
- `--self-test`: exits 0 and ends with `SELF-TEST PASS`
- `--smoke-check`: exits 0 and writes `SMOKE_OK` with checks for overlay visibility, click-through lock, status item, hotkeys (`3/3`), single-instance lock, rendered settings window, and initialized pipeline

The smoke check uses an in-memory credential store and a temporary settings file so it never modifies user credentials or settings.

## Manual live verification (not run by automated checks)

Automated tests deliberately do not require Discord or real API keys. To verify live behavior on a Mac:

1. Start the Discord desktop app and join a voice channel/call with German speech or audio.
2. Grant Dolmetscher audio-capture permission (see **Permissions**).
3. Open **Settings...**, leave the default **German → Turkish** pair (or choose another Source/Target Language), enter at least one STT key and choose a translation provider; click **Save**.
4. Choose **Start** from the menu bar or press `⌥S`. The menu-bar dot should turn blue (`MONITORING DISCORD ... WAITING FOR SPEECH · NO TX`) while Discord is silent.
5. While Discord audio is playing, the dot should turn green and the overlay should show source-language partial/committed text and the translation in the selected target language (German → Turkish by default); menu bar status should include the Discord PID and provider.
6. Press `⌥S` to pause (no audio/API transmission) and `⌥S` again to resume; choose **Stop** to clear subtitles.
7. Toggle `⌥T` for overlay visibility, `⌥⇧T` to unlock drag/resize, and verify the lock returns to click-through.
8. Confirm API keys appear as **Stored** in Settings after restart and are absent from `~/Library/Application Support/Dolmetscher/settings.json`.
9. Optionally set a very low session limit and verify the app stops at **Session limit reached**.

Expected limitation of automated verification: real Discord audio capture and real provider calls were not exercised because Discord was not running and no API keys were provided in this environment. The live steps above are the documented manual check.

## Layout

| Path | Purpose |
| --- | --- |
| `Package.swift` | Swift package: `DolmetscherCore` library, `Dolmetscher` menu-bar app, local CLT test harness target |
| `Sources/DolmetscherCore/` | Settings, Keychain store, providers, budget tracker, Discord process finder, CoreAudio tap capture, PCM conversion, pipeline |
| `Sources/Dolmetscher/` | AppKit/SwiftUI UI: overlay, settings, status item, Carbon hotkeys, smoke/self-test modes |
| `Sources/Testing/` | Minimal local `Testing` shim enabling plain `swift test` on Command Line Tools without Xcode/XCTest |
| `Tests/DolmetscherCoreTests/` | 52 automated tests plus local PCM fixture and mock URLs/WebSockets/providers |
| `scripts/build-app.sh` | Release build + `.app` bundle + ad-hoc codesign |
| `scripts/verify.sh` | Runs tests, build, self-test, and smoke check |
| `Info.plist` | Bundle metadata and `NSAudioCaptureUsageDescription` |
| `Dolmetscher.entitlements` | Audio input entitlement for the local ad-hoc bundle |

## Boundaries and limitations

- Local ad-hoc build only: no Developer ID signing, notarization, App Store packaging, or auto-update.
- macOS 14.2+ is required for CoreAudio process taps.
- Capturing Discord audio requires the user to grant audio-capture permission; denial is reported gracefully.
- API usage costs and provider availability are the user's responsibility; the in-app spend figure is an estimate.
- The existing Windows WPF app and Windows release workflow are unchanged.

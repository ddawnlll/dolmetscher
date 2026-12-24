# Dolmetscher

A lightweight Windows overlay that transcribes German speech from Discord and shows a live Turkish translation on top of your screen.

Dolmetscher captures **only Discord's audio output** using Windows process loopback (WASAPI), converts German speech to text, and translates it into Turkish in real time. Audio is speech-gated: while idle or waiting for someone to speak, nothing is transmitted to any API.

> Status: Windows x64 desktop app (WPF, .NET 8) with a native macOS port in [`macos/`](macos/README.md). The application code targets the Discord desktop client.

## macOS

A native Swift/SwiftUI menu-bar port lives in [`macos/`](macos/README.md). It builds with the Command Line Tools Swift toolchain (no Xcode or .NET required), uses CoreAudio process taps for Discord-only audio capture, stores API keys in macOS Keychain, defaults to German → Turkish with selectable source/target languages in Settings, and includes automated tests plus a smoke check:

```bash
cd macos
swift test
./scripts/build-app.sh
./scripts/verify.sh   # tests + build + self-test + smoke check
open build/Dolmetscher.app
```

See [`macos/README.md`](macos/README.md) for permissions, hotkeys, provider setup, and manual live verification steps.

## Download

Grab the latest release from the [Releases page](https://github.com/ddawnlll/dolmetscher/releases/latest).

Each release provides:

- `Dolmetscher-vX.Y.Z-win-x64.zip` — self-contained Windows x64 build; no .NET installation is required.
- `Dolmetscher-vX.Y.Z-win-x64.zip.sha256` — SHA-256 checksum for the zip.

Unzip the archive and run `Dolmetscher.exe`.

The executable is not code-signed, so Windows SmartScreen may show a warning on first launch. Verify the downloaded zip against the published `.sha256` file before running it if you want to double-check integrity:

```powershell
Get-FileHash .\Dolmetscher-v1.0.0-win-x64.zip -Algorithm SHA256
Get-Content .\Dolmetscher-v1.0.0-win-x64.zip.sha256
```

## Requirements

- Windows 10 or Windows 11, x64
- The Discord desktop app running with voice audio playing
- API key(s) for the speech-to-text provider you select (see below)
- Internet access to the selected STT and translation providers

The self-contained release does not require a separate .NET runtime.

## Setup

1. Start the Discord desktop app and join a voice call or channel.
2. Launch `Dolmetscher.exe`. It creates a tray icon and an overlay window.
3. Right-click the tray icon and choose **Settings...**.
4. Enter an API key for at least one speech-to-text provider:
   - **Deepgram** (`nova-3`) — default STT provider, key required
   - **Groq Cloud** (`whisper-large-v3-turbo`) — key required; free tier available
   - **ElevenLabs** (`scribe_v3_live`) — key required
5. Choose a translation provider:
   - **Google Fast** — free, no key required (falls back to MyMemory if rate-limited)
   - **MyMemory** — free, no key required (optional email)
   - **Google Cloud Translation** — API key required
   - **DeepL** — API key required
   - **OpenAI** — API key plus model name (default `gpt-4o-mini`)
6. Click **Save**. If a valid STT key is stored, monitoring starts automatically.

API keys are stored with the **Windows Credential Manager** (generic credentials under `Dolmetscher:*`) and are not written to the repository or settings file. Non-secret settings are saved to `%LOCALAPPDATA%\Dolmetscher\settings.json`.

## Usage

- **Overlay**: German transcript is shown first; the Turkish translation appears underneath.
- **Tray icon**: right-click for Start/Resume, Pause, Stop, overlay visibility, overlay unlock, Settings, and Exit.
- The overlay is click-through and locked by default. Unlock it to drag or resize it.

### Hotkeys

| Shortcut | Action |
| --- | --- |
| `Alt+T` | Show or hide the overlay |
| `Alt+Shift+T` | Lock or unlock overlay move/resize |
| `Alt+S` | Start, resume, or pause monitoring/transcription |

Unlocking the overlay lets you drag it to move and drag its edges to resize. Dolmetscher is single-instance: launching a second copy exits immediately while the existing instance keeps running.

### Session spending cap

The settings window includes an **estimated** session spending limit (default US$1.00) and an STT hourly rate field. The tracker multiplies streamed audio seconds by the configured hourly rate and estimates translation costs for Google Cloud, DeepL, and OpenAI. When the estimate reaches the limit, the pipeline stops and the overlay reports `Limit reached`.

These figures are estimates, not provider invoices. Set the STT rate to match your actual provider plan and check your provider dashboards for authoritative billing.

## How it works

1. Finds the running Discord process tree.
2. Captures only Discord's audio output using WASAPI process loopback.
3. Waits for speech activity before opening/streaming audio to the selected STT provider.
4. Streams partial transcripts and emits committed transcripts.
5. Translates German text to Turkish (live previews for free providers; queued translation for committed text).
6. Renders the transcript and translation in a topmost, click-through WPF overlay.

When paused or stopped, audio capture and API transmissions stop. When Discord audio is silent for an extended period, the STT connection is closed to avoid unnecessary usage.

## Privacy and costs

Audio is sent to your chosen speech-to-text provider, and text is sent to your chosen translation provider. Those providers' privacy policies and pricing apply. Google Fast and MyMemory may have usage limits. You are responsible for any API charges, and the in-app spending estimate is not a billing guarantee.

## Build from source

Requires the .NET 8 SDK on Windows.

```powershell
dotnet build Dolmetscher.csproj -c Release
```

To produce the same self-contained single-file layout used by releases:

```powershell
dotnet publish Dolmetscher.csproj `
  -c Release `
  -r win-x64 `
  --self-contained true `
  -p:PublishSingleFile=true `
  -p:IncludeNativeLibrariesForSelfExtract=true `
  -o publish/release
```

The project was originally built with the .NET 8 WPF SDK; `Dolmetscher.csproj` contains the target framework and version metadata.

## Releases

Pushing a version tag triggers the GitHub Actions release workflow:

```powershell
git tag v1.0.0
git push origin v1.0.0
```

The workflow builds on `windows-latest`, publishes a self-contained single-file `win-x64` executable, packages `Dolmetscher-v1.0.0-win-x64.zip`, computes its SHA-256 checksum, and creates a GitHub Release with both assets attached.

## Repository layout

| Path | Purpose |
| --- | --- |
| `App.xaml`, `App.xaml.cs` | Application startup, tray/overlay wiring, CLI self-test modes |
| `Models/` | Settings model and persisted values |
| `Services/` | Audio capture, STT clients, translation, credentials, pipeline, budget tracking |
| `UI/` | Overlay window, settings window, tray controller, native interop |
| `.github/workflows/release.yml` | Tag-driven Windows release build |

## License

[MIT](LICENSE)

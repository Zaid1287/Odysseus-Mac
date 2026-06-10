# Odysseus-Mac

Native macOS packaging for [Odysseus](https://github.com/pewdiepie-archdaemon/odysseus) — a self-hosted AI assistant.

This repo wraps the Odysseus web app into a portable `.app` bundle that opens in a native WKWebView window (same engine as Safari and Claude.app). No Python installation required by the end user.

## Requirements

**Apple Silicon (M-series) only.** This build targets `arm64` exclusively.

- macOS 12.0 or later
- M1, M2, M3, or M4 Mac

## Download

Download the latest DMG from [Releases](../../releases) and drag Odysseus to your Applications folder.

**First launch:** Right-click → Open (required once because the app is unsigned).

## First launch

On first launch, a setup dialog shows your temporary admin password. Write it down — it is shown once only. After logging in, go to Settings → Account to change it.

Data is stored at `~/Library/Application Support/Odysseus/`.

## Building from source

### Prerequisites

```bash
xcode-select --install
brew install python@3.11 create-dmg
```

### Layout

Both repos must be siblings:

```
parent/
├── odysseus/        ← main Odysseus app (clone from pewdiepie-archdaemon/odysseus)
└── Odysseus-Mac/    ← this repo
```

### Build

```bash
git clone https://github.com/pewdiepie-archdaemon/odysseus ../odysseus
./build.sh
```

Output: `dist/Odysseus-1.0.1-macOS-arm64.dmg`

All third-party inputs are pinned: the standalone Python runtime is verified
against a SHA-256 checksum, and SearXNG is checked out at a fixed commit
(`SEARXNG_COMMIT` in `build.sh`). To update SearXNG, bump that SHA.

### Signing and notarization (release builds)

By default the app is unsigned and users must right-click → Open once.
For public distribution, sign with a Developer ID and notarize:

```bash
CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./build.sh

# Notarize the DMG (requires an App Store Connect API key or app-specific password)
xcrun notarytool submit dist/Odysseus-*-macOS-arm64.dmg \
  --keychain-profile "notary" --wait
xcrun stapler staple dist/Odysseus-*-macOS-arm64.dmg
```

Signing uses `assets/entitlements.plist` (hardened runtime with the
exceptions CPython/PyInstaller need). Verify with:

```bash
spctl --assess --type open --context context:primary-signature dist/Odysseus-*.dmg
```

### What the build does

1. Creates a Python 3.11 venv and installs Odysseus dependencies + PyInstaller
2. Downloads a standalone Python 3.11 binary (arm64) for the SearXNG runtime
3. Clones SearXNG and installs it into the standalone Python
4. Runs PyInstaller to freeze the Odysseus app
5. Assembles `Odysseus.app` with all components
6. Packages a drag-to-install DMG

## Architecture

```
Odysseus.app/Contents/
├── MacOS/Odysseus          ← launcher.sh (entry point)
└── Resources/
    ├── odysseus_app/       ← PyInstaller-frozen Odysseus + all pip deps
    ├── searxng_runtime/    ← Standalone Python + SearXNG
    ├── config/searxng/     ← SearXNG settings template
    ├── bootstrap.py        ← First-launch setup
    └── .env.example        ← Default configuration template
```

**Runtime data** lives at `~/Library/Application Support/Odysseus/` — never inside the bundle.

## Logs

```
~/Library/Application Support/Odysseus/logs/
├── launcher.log    ← app startup/shutdown events
├── odysseus.log    ← FastAPI server output
├── searxng.log     ← SearXNG output
└── bootstrap.log   ← First-launch setup (password not logged)
```

## Platform

Intel Mac support is not planned. This packaging targets Apple Silicon exclusively.

## License

MIT

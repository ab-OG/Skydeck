# Install Skydeck

Skydeck 1.0.0 is a native menu-bar app for **Apple Silicon Macs on macOS 26 or later**. The optional on-device model needs **macOS 27** with Apple Intelligence available.

## Option A: download the app

1. Open the [Releases](https://github.com/ab-OG/Skydeck/releases) page and download `Skydeck-1.0.0-macos-arm64.zip`.
2. Unzip it and move `Skydeck.app` to `/Applications`.
3. Verify the download (optional but recommended):

   ```bash
   shasum -a 256 Skydeck-1.0.0-macos-arm64.zip
   ```

   Compare it with the checksum in the release notes.

### First launch and Gatekeeper

This build is signed with the project's own local certificate, not an Apple Developer ID, and it is **not notarized**. macOS will therefore warn on first launch:

- Right-click `Skydeck.app` → **Open**, then confirm **Open**; or
- Try to open it once, then go to **System Settings → Privacy & Security** and choose **Open Anyway**.

Only bypass the warning if you downloaded the app from this repository's Releases page and the checksum matches above.

### Permissions

Skydeck is a menu-bar app (no Dock icon; look for the sparkles icon). On first use macOS asks for:

| Permission | Used for |
|---|---|
| Screen & System Audio Recording | seeing the screen |
| Accessibility | reading controls, clicking, typing |
| Microphone | voice input |
| Speech Recognition | transcribing your speech on-device |

Grant each once. With a stable signing identity the grants survive app updates, but a different build may ask again.

### First run

1. Open the command bar with `⌃Space` (or the menu-bar icon).
2. Open **Settings → Models** and paste a provider key, or leave **On-device model (free)** enabled if your Mac supports it.
3. Press `⌃Space` and type a request such as “open Safari”, or click the microphone and speak.

## Option B: build from source

Needs Xcode 26+ with a Swift 6.2+ toolchain.

```bash
git clone https://github.com/ab-OG/Skydeck.git
cd Skydeck
swift test
scripts/setup_signing.sh          # once: a stable local signing identity
scripts/package_app.sh release    # -> dist/Skydeck.app
open dist/Skydeck.app
```

See [Setup](SETUP.md) for signing, entitlements and TCC details.

## Troubleshooting

- **“Skydeck is damaged” / cannot be opened:** remove the quarantine flag after verifying the checksum: `xattr -d com.apple.quarantine /Applications/Skydeck.app`.
- **No response to voice:** check Microphone and Speech Recognition in System Settings, and check whether the wake-word setting requires “Skydeck…” first.
- **Agent stops immediately:** moving the mouse or typing pauses a run; use Resume in the command bar.
- **Model errors:** check the provider key, credits and rate limit in Settings → Models. Free models may be unavailable upstream.

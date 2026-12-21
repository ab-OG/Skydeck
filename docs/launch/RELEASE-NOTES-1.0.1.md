# Skydeck 1.0.1

Patch release: the official app icon. No functional changes since 1.0.0.

## Download

- Asset: `Skydeck-1.0.1-macos-arm64.zip` (2.0 MB)
- SHA-256: `2f7975c0ffe06d79500371ec6f2f86dadb441f3d5dc90cdbf2686fc403637559`
- Release: <https://github.com/ab-OG/Skydeck/releases/tag/v1.0.1>
- Requires **macOS 26+ on Apple Silicon**. The optional on-device model needs **macOS 27** with Apple Intelligence available.

## What changed

- New official app icon, generated from the editable SVG in `Resources/AppIcon/` and included in the app bundle (`CFBundleIconFile`), so Finder, About and alerts show it.
- Windows `.ico` assets are in the repository for a future Windows build; there is no Windows app yet.
- Version 1.0.1 (build 2).

## Installation

1. Download and unzip the asset.
2. Move `Skydeck.app` to Applications.
3. Right-click → Open on first launch. The build is signed with the project's local certificate and is **not notarized by Apple**, so macOS warns once.
4. Grant Screen Recording, Accessibility, Microphone and Speech Recognition once.
5. Add a provider key in Settings → Models, or use the free on-device model on macOS 27.

Details, checksum verification and troubleshooting: [docs/INSTALL.md](../INSTALL.md).

## Verification

- `swift test`: **109 tests in 12 suites pass**.
- Release build succeeds; `codesign --verify --deep --strict` passes.
- The bundle contains `Contents/Resources/Skydeck.icns`, `CFBundleIconFile = Skydeck`, and version 1.0.1 (build 2).
- The published archive was downloaded back from GitHub and its SHA-256 matched.
- Not verified: installation on a fresh Mac, a representative task on another machine, and the live demo recording.

## Known limitations

- One display is observed at a time.
- Quality and speed depend on the chosen model; free models can be throttled or unavailable.
- The on-device model needs macOS 27 and is much weaker than a frontier model.
- Provider quotas, limits and prices change.
- The agent runs with your user account's access; approval gates reduce but do not remove that risk.

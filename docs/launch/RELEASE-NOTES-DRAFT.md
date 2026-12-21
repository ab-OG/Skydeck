# Skydeck 1.0.0

Native macOS computer-use agent. Swift 6 + SwiftUI, MIT licensed.

## Download

- Asset: `Skydeck-1.0.0-macos-arm64.zip` (768 KB)
- SHA-256: `bfd086f08b85433ca418b039d7d70b1d55a67035a7c986bd80acf63d321d6386`
- Release link: <https://github.com/ab-OG/Skydeck/releases> (fill in the tag URL when published)
- Requires **macOS 26+ on Apple Silicon**. The optional on-device model needs **macOS 27** with Apple Intelligence available.

## Highlights

- Floating command bar with typed requests and hands-free voice (on-device speech recognition).
- Screen-aware agent loop: Accessibility element map plus screenshots, executed with `AXUIElement` first and `CGEvent` as fallback.
- Quick commands that open apps or websites and run web searches without a model call.
- Approval gates before destructive clicks, sending messages, shell commands, Finder deletes and secret-shaped text; answer by voice ("approve"/"deny", with a ping) or with the buttons.
- Takeover pause/resume: moving the mouse or typing pauses a run; double-Esc aborts it.
- Steering, live overlay guidance, custom instructions and memory reset.
- Multiple provider keys (OpenRouter, Gemini, Mistral) with automatic failover, retry-aware cooldowns and a visible active provider.
- Optional free Apple on-device model on macOS 27.
- Privacy: screenshots are kept in memory only and never written to disk.

## Installation

1. Download and unzip the asset.
2. Move `Skydeck.app` to Applications.
3. Right-click → Open on first launch (the build is locally signed and not notarized).
4. Grant Screen Recording, Accessibility, Microphone and Speech Recognition once.
5. Add a provider key in Settings → Models, or use the on-device model.

Full steps, checksum verification and troubleshooting: [docs/INSTALL.md](../INSTALL.md).

Alternatively build from source with Xcode 26+: `swift build`, `scripts/setup_signing.sh`, `scripts/package_app.sh release`.

## Verification

- `swift test`: **109 tests in 12 suites pass** (Swift 6.4.4, Xcode 27.3, macOS 27.2.1, Apple Silicon).
- `swift build -c release` succeeds and the packaged app's signature verifies (`codesign --verify --deep --strict`).
- `Skydeck.app --doctor` passes on the build machine (permissions and credentials present).
- Not yet verified: installation on a fresh Mac, a representative task on another machine, and the live demo recording. The build is signed with a local certificate and is not notarized by Apple.

## Known limitations

- One display is observed at a time (the display with the frontmost window).
- Quality and speed depend on the chosen model. Free models can be throttled or unavailable, and small models may repeat actions or finish early.
- The on-device model needs macOS 27 and is much weaker than a frontier model.
- Provider quotas, limits and prices change; check the provider's dashboard.
- The agent runs with your user account's access. Approval gates reduce but do not remove that risk.

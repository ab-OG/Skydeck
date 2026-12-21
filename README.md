# Skydeck

A native, ultra-light macOS computer-use agent in the spirit of OpenAI's
[Skydive](https://openai.com/index/meet-skydive/): it watches your screen,
understands the Accessibility tree, and clicks, types and scrolls for you
through an OpenRouter vision model. See the
[Skydive comparison](docs/SKYDIVE-COMPARISON.md) for a researched feature map.

Pure Swift 6 + SwiftUI. No Electron, no Python server, no local model weights.
Idle memory measured at ~100 MB RSS on an Apple Silicon Mac.

## What it does

- **Continuous screen awareness** via ScreenCaptureKit, downscaled JPEG frames
  encoded in memory only (never written to disk), skipped when the screen has
  not meaningfully changed.
- **Hybrid native execution**: Accessibility (`AXUIElement`) element targeting
  first, `CGEvent` coordinates/typing/shortcuts as the fallback.
- **Voice + text**: global `⌃Space` command bar, one-click hands-free voice mode
  (`⌥Space` from anywhere) with Apple's on-device `SFSpeechRecognizer`; every
  finished utterance is submitted automatically as a goal or a steer.
- **Click-through overlay** that glows around the element it is about to act
  on, or guides you with arrows/callouts.
- **Kill switch**: double-tap `Esc` within one second, or move the physical
  mouse, to abort instantly.
- **Safety gates**: confirmation before destructive clicks, sends, shell
  commands, secrets and secure fields.
- **Provider fallback**: save keys for OpenRouter, Gemini and Mistral; when the
  active provider is rate-limited, out of credits or down, the same request is
  retried on the next one automatically (Settings → Models). Providers are
  cooled down for as long as their retry interval says, and the bar shows which
  provider answered.
- **Free on-device option**: on macOS 27+, Apple's on-device Foundation Model can
  drive the agent with no API key and no cost (it sees screenshots and calls
  tools); any failure falls back to your configured provider.

## Requirements

- Apple Silicon Mac, macOS 26 or later
- Xcode 26+ / Swift 6.2+ toolchain (developed on Swift 6.4.4, Xcode 27.3)
- An OpenRouter API key (or any OpenAI-compatible endpoint)

## Quick start

```bash
cd Skydeck
swift build          # compile
swift test           # 109 unit tests
scripts/setup_signing.sh   # once: creates a stable local signing identity
scripts/package_app.sh release
open dist/Skydeck.app
```

Diagnostics for permissions, credentials and provider state:

```bash
open dist/Skydeck.app --args --doctor
open dist/Skydeck.app --args --selftest
```

Grant the permission groups once (Screen Recording, Accessibility, Microphone +
Speech Recognition) and paste your API key once in the command bar or
**Settings → Models**. Both grants and the key survive future rebuilds:
`scripts/setup_signing.sh` creates a local signing certificate so the app keeps
one identity, and the key is kept in `~/Library/Application Support/Skydeck/credentials.json`
(owner-only `0600`). See [docs/SETUP.md](docs/SETUP.md).

Then just talk: **“Skydeck, open WhatsApp”**, **“Skydeck, search for …”**, or
press `⌃Space` to type. “Open app”, “open site” and “search” commands run
locally without using the model.

## Model presets

Verified against the live OpenRouter catalogue on 2026-12-18:

| Preset | Model ID | Notes |
|---|---|---|
| Nemotron 3.5 Super VL | `nvidia/nemotron-3.5-super-vl:free` | Free, vision + tools, 1M ctx |
| Gemma 4 31B | `google/gemma-4-31b-it:free` | Free, vision + tools, 262K ctx |
| OpenRouter Free Router | `openrouter/free` | Free, auto-picks a capable free model |
| DeepSeek V4.1 Flash | `deepseek/deepseek-v4.1-flash` | Fast & cheap, vision + tools |
| Custom | any ID | Your own base URL and model ID |

Free models are limited (20 req/min; 50 req/day, or 1,000/day once you have
bought ≥ 9 credits). Skydeck shows the authoritative counter from
`GET /api/v1/key` in the command bar and Settings.

## Project layout

```
Skydeck/
├── Package.swift                  SwiftPM manifest (macOS 26, Swift 6 mode)
├── Sources/Skydeck/
│   ├── App/                       AppState, AppDelegate, @main scene
│   ├── Core/                      DTOs, models, settings, credentials, tool catalog
│   ├── Networking/                OpenRouterClient (async URLSession)
│   ├── Vision/                    ScreenStreamer + JPEGFramer
│   ├── Input/                     AccessibilityExecutor, hotkeys, voice, shell
│   ├── Overlay/                   Click-through annotation NSPanel + canvas
│   ├── Safety/                    SafetyPolicy approval heuristics
│   ├── Agent/                     AgentLoop state machine + prompts
│   └── UI/                        Command bar, settings, menu bar, activity log
├── Tests/SkydeckTests/            109 tests across 12 suites
├── Resources/                     Info.plist, entitlements
├── scripts/                       setup_signing.sh, package_app.sh, doctor.sh
└── docs/                          ARCHITECTURE, SETUP, design doc
```

## Docs

- [Skydive comparison](docs/SKYDIVE-COMPARISON.md) — what OpenAI's agent does vs. this one
- [Architecture](docs/ARCHITECTURE.md) — data flow, concurrency model, memory budget
- [Setup & permissions](docs/SETUP.md) — Info.plist keys, entitlements, TCC grants
- [Design doc](docs/superpowers/specs/2026-12-18-skydeck-design.md) — goals, trade-offs, decisions

## Known limitations

- Permission grants (TCC) are tied to the code signature. With the stable local
  identity from `scripts/setup_signing.sh` they persist across rebuilds; an
  ad-hoc signed build gets a new identity every time and must be re-granted.
- The API key is stored in a user-private file rather than the login Keychain:
  macOS pins Keychain item access to the exact binary for locally signed apps,
  which made every rebuild ask for the login keychain password.
- `⌃Space` is also macOS's default "previous input source" shortcut; disable that
  in System Settings if it steals the hotkey.
- Voice mode needs Microphone + Speech Recognition permission the first time.
- One display is observed at a time (the main display by default).
- Free OpenRouter models rotate; if a preset disappears, pick another or use
  `openrouter/free`.

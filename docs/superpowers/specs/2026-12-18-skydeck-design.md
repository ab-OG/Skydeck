# Skydeck design

Date: 2026-12-18
Status: implemented

## Intent and why

Recreate OpenAI's Skydive computer-use agent as a genuinely native macOS app
that a developer can read end-to-end, and improve on it with Accessibility-tree
element targeting, voice input, an annotated click-through overlay, and hard
safety stops. The "why" behind the constraints: computer-use agents spend most
of their time idle and most of their value on reliability, so the app should be
invisible in memory, exact in its clicks and stoppable in one gesture.

## Goals

- Continuous screen awareness without disk writes or a background render loop.
- One action per model turn, verified against a fresh observation.
- AX-first element targeting; CGEvent only as the fallback.
- Text and voice input, plus mid-run steering and interruption.
- Visible, click-through annotations of what the agent will do or wants you to do.
- Immediate abort (double Esc or a mouse grab) and approval gates before
  irreversible actions.
- Configurable provider: OpenRouter presets, or any OpenAI-compatible endpoint.

## Non-goals

- Local LLM inference (no weights, no Ollama/llama.cpp).
- Cross-platform support or a web UI.
- Sandboxing / App Store distribution.
- Multi-display simultaneous capture; one display at a time.
- A full automation scripting language; the model's tool calls are the program.

## Anti-goals (would count as failure)

- An Electron or Python daemon hiding under a Swift shell.
- Idle memory above ~150 MB or unbounded history growth.
- Silent execution of destructive actions.
- Coordinates that drift because of image/point scale confusion.
- Leaking screenshots or API keys to disk.

## Constraints

- Apple Silicon, macOS 26+, 16 GB unified memory.
- Swift 6 language mode, strict concurrency.
- Pure Apple frameworks; zero third-party dependencies.
- API keys only in the Keychain.

## Approaches considered

**A. Electron/TypeScript shell around a local model.** Fastest to prototype and
best cross-platform, but violates every hard constraint: heavy runtime, local
weights, no native AX access without helpers. Rejected.

**B. Native SwiftUI app, pull-based ScreenCaptureKit, AX-first executor,
async URLSession model client.** Smallest memory footprint, direct access to
AXUIElement/CGEvent/SFSpeechRecognizer, and fully unit-testable by injecting the
model client and executor closures. Chosen.

**C. Browser-only agent via Playwright/CDP.** Reliable inside web pages and
useless outside the browser; the point of Skydive is the whole desktop.
Rejected as the primary, kept as a future "web fast path" idea.

## Decisions

1. **Pull-based capture, not a long-lived `SCStream`.** The model must see the
   screen after its last action, never a stale queued frame; one-shot
   `SCScreenshotManager` captures also retain exactly one bitmap at a time.
   Frame-diffing runs on a 32-px luma thumbnail before JPEG encoding.
2. **MainActor for all AX/CG/AppKit state.** Those types are not `Sendable`;
   keeping them on one actor removes data races by construction. Only network
   I/O and shell pipes leave the main actor.
3. **`AgentLoop.Dependencies` as the test seam.** Closures for observe,
   execute and API-key lookup let the whole state machine run in tests with a
   scripted model and no real UI automation.
4. **Sealed AX snapshots.** Element IDs are rejected unless they belong to the
   snapshot the model just saw.
5. **Command bar focus choreography.** The panel is key while you type, then
   "passive" (non-key) while the agent drives other apps, otherwise synthesized
   keystrokes would land in Skydeck's own text field.
6. **Approval card in-app rather than a modal alert.** Same gate, less jarring,
   and it documents the exact action (including the shell command).
7. **Carbon hotkeys.** `RegisterEventHotKey` needs no third-party library and
   works globally; Escape is only registered while a run is armed.
8. **Model presets are data, not code.** `ModelPreset.all` is the single place
   to add or change providers; all four requested IDs were verified against
   the live OpenRouter catalogue.

## What is left to the builder

- Multi-display switching and per-display overlays.
- Streaming responses (SSE) for lower time-to-first-token.
- A richer overlay (numbered element badges for all AX nodes).
- Per-app AX quirk tables (some Electron apps expose shallow trees).
- Signed/notarized distribution and an app icon.
- Optional web fast path (approach C) when the target is a browser.

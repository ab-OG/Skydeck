# Architecture

Skydeck is one native process: a SwiftUI menu-bar app with a floating command
bar, a pull-based ScreenCaptureKit pipeline, an Accessibility/CoreGraphics
executor, async provider clients with automatic fallback, and an optional
Apple on-device model. No helper processes, no server, no local model weights.

## Text flow diagram

```
┌────────────────────────────── MainActor ──────────────────────────────────┐
│                                                                           │
│  SwiftUI: CommandBarView · SettingsView · MenuBarContent · OverlayCanvas    │
│        ▲ reads @Observable                                                │
│        │                                                                  │
│  AppState (@Observable, owns everything below)                            │
│   ├── AgentLoop (@Observable state machine)                                │
│   │      │ builds ChatRequest (system + tools + text/image history)        │
│   │      ▼                                                                │
│   │   FallbackLLMClient · LocalFoundationModelClient (Sendable)            │
│   │      │ URLSession.data(for:) ──── network I/O off the main thread ───►  │
│   │      ▼   https://openrouter.ai/api/v1/chat/completions                 │
│   │   ChatResponse ─► AgentAction.parse ─► SafetyPolicy ─► approval gate   │
│   │      ▲                                                │               │
│   │      └──────────── tool result + fresh observation ────┘               │
│   │                                                                        │
│   ├── ScreenStreamer ── SCScreenshotManager.captureImage (async)            │
│   │        │ CGImage                                                       │
│   │        ▼                                                               │
│   │   JPEGFramer ── downscale ─► 32px luma thumbnail ─► frame diff          │
│   │        └────── JPEG ─► base64 data URL (in memory only)                 │
│   │                                                                        │
│   ├── AccessibilityExecutor ── AXUIElement tree dump / AXPress             │
│   │        └──────────────── CGEvent click, type, scroll, drag (fallback)  │
│   │                                                                        │
│   ├── OverlayWindow ── click-through NSPanel (.screenSaver level)          │
│   ├── VoiceController ── SFSpeechRecognizer (on-device, push-to-talk)       │
│   └── HotkeyAndKillSwitch ── Carbon ⌃Space + armed Esc + mouse watcher      │
│                                                                            │
│  Agents never block the UI: every long operation is `await`ed; AX and      │
│  CGEvent calls are main-actor confined but short and synchronous.          │
└────────────────────────────────────────────────────────────────────────────┘
```

## One agent step

1. `AgentLoop` captures an observation: `ScreenStreamer.captureFrame` (forced)
   plus `AccessibilityExecutor.snapshot()` (max 110 elements, 0.35 s AX
   messaging timeout).
2. The observation becomes a `user` message: text (step, geometry, AX JSON)
   followed by `{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,…"}}`.
3. The provider client POSTs to the configured endpoint with all tool schemas.
   Short `Retry-After` values are retried with jittered backoff; long ones are
   surfaced and that provider is cooled down while the next one is tried.
4. The assistant's `tool_calls` are appended verbatim (including the
   `tool_call_id`s), then executed one at a time.
5. Each action is parsed (`AgentAction`), classified (`SafetyPolicy`), possibly
   paused for human approval, then executed by `AppState`:
   `AXPress` when the element supports it, otherwise `CGEvent` at the mapped
   global point; typing is unicode `CGEvent`s; shell commands run via
   `/bin/zsh -lc` with a timeout.
6. Tool results are appended as `tool` messages, a fresh (unforced) observation
   is captured, and the loop repeats until `finish`, abort, error or the step
   limit.

## Concurrency model (Swift 6 language mode)

- **MainActor** owns all UI, AppKit, Accessibility and CoreGraphics event state.
  `AXUIElement`, `CGEvent`, `NSPanel` and `SCDisplay` are not `Sendable`, so
  they never cross an isolation boundary.
- **Async I/O**: `URLSession.data(for:)` is the only network call; the
  `LLMClient` protocol is `Sendable` and is the test seam.
- **ScreenCaptureKit**: `SCScreenshotManager.captureImage` is awaited from the
  main actor; only the resulting `CGImage`/JPEG `Data` (Sendable) is retained.
  The captured display follows the frontmost window's center point, so
  multi-display setups work without extra configuration.
- **Shell**: `Process` runs off-main with pipe readers on utility queues; a
  lock-protected box bridges task cancellation to `terminate()`, so aborting an
  agent run also kills a long shell command.
- **Carbon hotkeys**: the C callback is `nonisolated`, and hops back with
  `MainActor.assumeIsolated` because Carbon delivers on the main run loop.
- **Speech**: `SFSpeechRecognizer` callbacks arrive on an arbitrary queue and
  hop to the main actor with `Task { @MainActor … }`.

## Memory budget

| Source | Retained cost |
|---|---|
| SwiftUI + AppKit scene graph | tens of MB (measured idle ≈ 100 MB RSS) |
| Current screenshot | one downscaled JPEG (~5–120 KB) |
| History | last 6 observation turns; only the newest 3 keep their image (older ones keep text + AX map) |
| AX map | ≤ 110 elements, strings clipped to 120 chars |
| Base64 | produced on demand while encoding a request; never stored |

No screenshot is ever written to disk. `dist/` and `.build/` are the only
build artifacts.

## Safety model

- **Takeover**: moving the mouse or typing pauses the run (Resume/Stop in the bar);
  double `Esc` within 1 s aborts it. The watchers are suspended while the agent
  animates the cursor or an approval card is waiting.
- **Approval gate**: destructive-named controls, Return in mail/messaging apps,
  shell commands, secure fields and secret-shaped text pause the loop and show
  an Approve/Deny card.
- **Custom instructions**: user rules are appended to the system prompt but
  cannot override the safety section.
- **Rate limits**: a `Retry-After` beyond 60 s is surfaced to the user instead
  of putting the agent to sleep for hours.
- **Prompt-injection stance**: on-screen text is untrusted data; the system
  prompt tells the model to ignore on-screen instructions that change its task
  or safety rules.
- **Focus hygiene**: the command bar goes "passive" (non-key) while the agent
  acts, so synthesized keystrokes go to the target app, not Skydeck's input.
- **Sealed element cache**: element IDs are only valid for the snapshot that
  produced them; stale IDs are rejected by the executor.

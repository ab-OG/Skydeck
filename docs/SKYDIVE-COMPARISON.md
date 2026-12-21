# Skydeck vs. OpenAI Skydive

Research date: 2026-12-19. Sources (fetched directly, not from memory):

- OpenAI, "Meet Skydive" (2026-12-14, updated 2026-12-18 for Windows): <https://openai.com/index/meet-skydive/>
- ChatGPT Learn, "Skydive": <https://learn.chatgpt.com/docs/features/skydive>
- Skydeck claims come from this repo and its runtime log (`~/Library/Logs/Skydeck/skydeck.log`).

Both are macOS computer-use agents: you speak or type, the agent sees your screen, and it clicks, types and scrolls across real apps. They differ in how they perceive the screen, how fast they act, who owns the model, and how they handle your control.

## What Skydive does (from the official pages)

- Runs inside the ChatGPT desktop app on **macOS 26+** and, since 2026-12-18, **Windows 10 (2004+)/11**.
- **Streams live video of the whole desktop and live microphone audio** to the model, so it can start acting while you are still speaking.
- Typed or voice input, switchable mid-session; voice mode hears you continuously.
- Draws text, annotations and simple visuals on an overlay; colors are customizable on request.
- **Interrupt and steer at any time.** Moving the mouse or typing in another app takes over; Skydive can **resume when you pause**.
- Stop with the on-screen Stop button, `Esc` twice within one second, or the start shortcut (`⌃Space` on Mac by default).
- Settings: shortcut, custom instructions, mouse speed, model speed (Default/Fastest), "Keep focus in Skydive", memory reset.
- Real-time safety checks that can block an action before it happens; pauses for review before sending messages or permanently deleting files.
- Does not store screen images, video or microphone audio; may keep a transcript, a text summary of the screen, and an action record when safety checks flag something.
- Availability: ChatGPT Pro (outside the EEA, UK, Switzerland) and Business Premium (globally). Usage draws from ChatGPT/Codex limits, including while listening.
- OpenAI's published speed claims: **17× faster (Default) / 26× faster (Fastest)** than its previous ChatGPT computer use on a see-and-click speed test; on OSWorld 2.1, **~2 minutes per task vs ~11 minutes** with similar accuracy (human median is 1.6 hours).

## What Skydeck is (this repo)

- A native Swift 6 / SwiftUI macOS app (SwiftPM, zero third-party dependencies), signed with a stable local identity so permissions survive rebuilds.
- Pull-based **ScreenCaptureKit** screenshots, JPEG-encoded in memory, frame-diffed; a compact **Accessibility element map** accompanies each frame.
- Acts with **AXUIElement first**, CGEvents as fallback; executes on the user's real desktop, not a remote VM.
- **Model-agnostic**: any OpenRouter or OpenAI-compatible vision/tool-calling model with the user's own key (currently DeepSeek V4.1 Flash). No local model weights; idle footprint target under 150 MB.
- Hands-free voice via on-device `SFSpeechRecognizer`, continuous listening, endpointed utterances, deterministic local commands ("open WhatsApp", "search …").
- Floating command bar (`⌃Space`) plus an overlay for highlights and toasts.
- Approval gates for destructive clicks, Return in messaging apps, shell commands, secure fields and secret-shaped text. Approvals can be answered by **voice** ("approve"/"deny"), by button, and with an audible **Ping**. Shell commands that could terminate every app are **refused outright**, and a targeted `close_app` tool exists for closing one named app at a time.
- Kill switch: double `Esc` or physical mouse movement **aborts** a run (the mouse watch pauses while an approval is pending).
- Measured latency (this repo's log, 11 samples): **~3.07 s mean model round trip per step** (1.76–4.90 s), plus **~0.5–1.4 s per step of loop overhead**; voice endpoint is 700 ms of silence (1400 ms after a comma/conjunction).

## Side-by-side

| Capability | Skydive | Skydeck (this repo) |
|---|---|---|
| Host app | ChatGPT desktop app | Standalone menu-bar app |
| Platforms | macOS 26+, Windows | macOS (Apple Silicon) |
| Sees the screen | Live video stream | Pull-based screenshots, frame-diffed |
| Hears you | Live audio stream, acts while you speak | On-device speech, acts after the utterance is endpointed |
| Input | Text + streaming voice | Text + continuous voice |
| Acts on the desktop | Yes (real desktop) | Yes (real desktop) |
| Element targeting | Model-driven visual grounding | AX map with per-observation IDs, then coordinates |
| Overlay | Text, drawings, annotations, colors | Glowing highlight, arrow, circle, callout, toast |
| Interrupt / steer | Yes; mouse/typing takeover, **resumes when you pause** | Yes; mouse/typing takeover **pauses** the run, Resume/Stop in the bar (or say "resume"); double-Esc still aborts |
| Approval before risky action | Yes, pauses a few seconds | Yes, blocks until answered; voice or button |
| Stop mechanisms | Stop button, double Esc, shortcut | Double Esc, Stop button, `⌃Space` bar |
| Cursor speed | Configurable | Smooth/instant + 0.25–2.0× |
| Custom instructions | Yes | Yes |
| Memory reset | Yes | Yes |
| Data retention | No images/audio kept; transcript/summary may be kept | No screenshots on disk; in-memory history trimmed |
| Model / provider | OpenAI GPT-6 family, hosted | Any OpenRouter/OpenAI-compatible model, your key |
| Cost | ChatGPT Pro / Business Premium (usage-limited) | Your provider's price; free tier available |
| Open source | No | Yes: pure Swift, zero dependencies |

## Speed and benchmarks: what is comparable

Skydive's numbers are OpenAI's own claims for its model and its streaming stack; Skydeck has **no benchmark run at all**, so there is no honest accuracy comparison to make. What can be said:

- Skydive's architecture (continuous video/audio into a frontier model with a rebuilt inference stack) is built for speed; Skydeck is a thin shell around a general chat model, and its measured ~3 s model latency per step dominates its own delay.
- Skydeck's pull-based capture uses far less bandwidth and memory than a video stream, but it cannot act while you are still speaking.
- Skydeck's remaining latency work is tracked in `docs/HANDOFF-2026-12-19-latency.md`.

## Safety and control

- Skydive: real-time safeguards that can block actions, review pauses, and a takeover model where user input always wins and the agent can resume.
- Skydeck: explicit local gates (approval for destructive actions, sends, shell, secrets, Finder deletes), a hard deny for bulk termination, voice approval with a ping, and a takeover model added on 2026-12-19: moving the mouse or typing **pauses** the run at the next safe boundary, with Resume/Stop in the bar; double-Esc still aborts. The agent can never act while paused.

## Parity status (2026-12-19)

Matched, at least in spirit:

- Voice and typed input, continuous listening, steer/queue mid-run.
- Takeover pause and resume (new), explicit stop (double Esc, Stop button).
- Overlay annotations, custom instructions, memory reset, mouse speed.
- Approval gates before risky actions, with review before sends and deletes.
- No retention of screen images or microphone audio.

Not matched, and why:

- **Live video + audio streamed into the model, acting while you speak.** Skydeck talks to chat-completions models, which accept discrete text/image messages per request; they have no realtime media-token input. The closest approximations already in the app are continuous on-device speech recognition and a fresh ScreenCaptureKit frame attached to every request. Matching this fully needs a realtime multimodal API (or a local model, which this Mac's constraints rule out).
- **Frontier-model speed and benchmark-tuned accuracy.** Skydeck is model-agnostic and depends on the model you configure; it has no OSWorld-class benchmark result.
- **On-screen text responses with customizable colors.** The overlay draws highlights/arrows/circles/toasts, not free-form colored text.

## Privacy

- Skydive: images, video and audio are not retained; transcripts, screen summaries and action records may be kept when safety flags something.
- Skydeck: screenshots live only in memory and are sent to the model provider you configured; speech recognition prefers on-device; the local log records event metadata (typed text and shell commands only as lengths), never screen images.

## Deliberate differences and honest gaps

- **Pull-based capture instead of live video** (lower memory/tokens, higher latency).
- **Pause on takeover instead of seamless continuation while you type**: Skydeck pauses and asks you to Resume, so it can never act while you think you have control.
- **Bring your own model** (cheaper, auditable, but quality depends on the chosen model).
- Not reproduced yet: live audio/video streaming, acting while you speak, frontier-model speed and benchmark-tuned accuracy, on-screen text responses with customizable colors.
- Skydeck has extra local safety tooling Skydive's docs do not describe: voice approval, hard policy denies, per-step latency logging.

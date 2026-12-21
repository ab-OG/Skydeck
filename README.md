<p align="center">
  <img src="docs/launch/mark.png" width="104" alt="Skydeck brand mark">
</p>

# Skydeck

**Use your Mac with voice or text.**

Skydeck is a native macOS computer-use agent built with Swift 6 and SwiftUI. Describe a task, follow its progress, and give it new instructions as it works.

![Skydeck launch artwork](docs/launch/social-card.png)

## What you can do

- Open apps and websites or start a web search with quick commands.
- Ask Skydeck to navigate apps, click controls, type and scroll.
- Use the floating command bar or hands-free voice mode.
- Follow on-screen guidance and steer a task while it runs.
- Choose a model provider and configure fallback providers in Settings.

[Watch the animated concept teaser](docs/launch/illustrative-teaser.mp4). The teaser illustrates the product concept. It contains no live app footage.

## Requirements

- Apple Silicon Mac with macOS 26 or later
- Xcode 26 or later and Swift 6.2 or later to build from source
- A compatible provider and API key for cloud model tasks

The optional Apple on-device model requires macOS 27 or later and system model availability. Quick commands can work without a model call. Model availability and costs depend on the provider.

## Download and install

<p><img src="docs/launch/app-icon.png" width="64" alt="Skydeck app icon"></p>

Grab the app from the [v1.0.0 release](https://github.com/ab-OG/Skydeck/releases/tag/v1.0.0): `Skydeck-1.0.0-macos-arm64.zip`. Unzip it, move `Skydeck.app` to Applications and open it. The build is signed with the project's own certificate and is not notarized, so macOS asks you to confirm the first launch (right-click → Open). See [Install](docs/INSTALL.md) for the checksum check, Gatekeeper steps, permissions and troubleshooting.

## Build from source

Clone the repository and enter its directory.

```bash
git clone https://github.com/ab-OG/Skydeck.git
cd Skydeck
swift build
```

For the app bundle, follow the setup steps in [Setup](docs/SETUP.md), then run:

```bash
scripts/package_app.sh release
open dist/Skydeck.app
```

## Get started

1. Open Skydeck from the menu bar.
2. Follow the macOS permission prompts for the features you use.
3. In Settings → Models, configure your preferred provider or check the on-device option if available.
4. Press Control + Space to open the command bar.
5. Type a request such as “open Safari” or select the microphone for voice input.

Moving the mouse or typing pauses a running task. Use the command bar to resume or stop it.

Background voice commands follow the wake-word setting. The default is to start a command with “Skydeck”.

## Models and usage

Skydeck sends each step to a vision model that supports **image input and tool calls**. Text-only models cannot see the screen.

| Provider | Key needed | Notes |
|---|---|---|
| OpenRouter | yes | Default. Free vision models exist but are often rate-limited or down; the free allowance was 50 requests/day in December 2026 (1,000 with purchased credits), about 20 requests/minute. |
| Google Gemini | yes | OpenAI-compatible endpoint. Free-tier quotas vary by model and change often. |
| Mistral | yes | The account needs an API subscription. |
| Apple on-device | no | macOS 27+ with Apple Intelligence. Free and private, but a small model with a limited context window. |
| Any OpenAI-compatible | yes | Settings → Model → Custom with your base URL and model ID. |

A visual task makes several model requests, one per step. Speed depends mainly on the model: a few seconds per step with a cloud model, much longer when a free model is throttled. Provider limits, response times and costs can affect a task; check the active provider's dashboard for its current allowance.

## Known limitations

- One display is observed at a time (the display with the frontmost window).
- Quality depends on the chosen model; small or free models may repeat actions or finish early.
- Free provider models and quotas can change or be unavailable upstream.
- The on-device model needs macOS 27 and cannot match a frontier model.
- The downloadable build is signed locally and not notarized, so macOS warns on first launch.
- Approval gates protect destructive actions, but the agent acts with your user account's access: read commands before approving.

## How it works

Skydeck observes the screen and uses macOS accessibility information to identify controls. For cloud visual tasks, the configured provider receives the context used to choose the next action. Review your provider's terms before using it with sensitive content.

Read the [architecture](docs/ARCHITECTURE.md) for implementation details and the [Skydive comparison](docs/SKYDIVE-COMPARISON.md) for context on the project.

## Contributing

Issues and feature suggestions are welcome. Include your macOS version, model preset, expected result and observed result. Share only sample content in screenshots or logs.

See [Contributing](CONTRIBUTING.md) for development steps.

## License

Skydeck is available under the [MIT License](LICENSE).

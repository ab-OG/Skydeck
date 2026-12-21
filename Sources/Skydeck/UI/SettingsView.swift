import SwiftUI

/// Settings window with five focused panes. All API keys go straight to the
/// private credential file; nothing secret is ever written to UserDefaults.
struct SettingsView: View {
    let state: AppState

    var body: some View {
        TabView {
            ModelsSettingsView(settings: state.settings, state: state)
                .tabItem { Label("Models", systemImage: "cpu") }
            CaptureSettingsView(settings: state.settings)
                .tabItem { Label("Capture", systemImage: "rectangle.dashed") }
            BehaviorSettingsView(settings: state.settings, state: state)
                .tabItem { Label("Behavior", systemImage: "switch.2") }
            ActivityLogView(state: state)
                .tabItem { Label("Activity", systemImage: "list.bullet.rectangle") }
            PermissionsSettingsView(state: state)
                .tabItem { Label("Permissions", systemImage: "lock.shield") }
        }
        .frame(width: 600, height: 540)
    }
}

// MARK: - Models

private struct ModelsSettingsView: View {
    @Bindable var settings: SettingsStore
    let state: AppState

    @State private var keyDraft = ""
    @State private var keyMessage: String?
    @State private var fallbackKeyDrafts: [String: String] = [:]

    var body: some View {
        Form {
            Section("Provider") {
                TextField("Base URL", text: $settings.baseURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                HStack {
                    SecureField("Paste API key (saved privately for this user)", text: $keyDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            settings.apiKey = keyDraft
                            keyDraft = ""
                            keyMessage = settings.lastCredentialError ?? "Saved privately for this user."
                            state.refreshFreeTierUsage(force: true)
                        }
                    Button("Save") {
                        settings.apiKey = keyDraft
                        keyDraft = ""
                        keyMessage = settings.lastCredentialError ?? "Saved privately for this user."
                        state.refreshFreeTierUsage(force: true)
                    }
                    .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Clear") {
                        settings.apiKey = nil
                        keyMessage = "Key removed."
                    }
                    .disabled(!settings.hasStoredAPIKey)
                }
                HStack(spacing: 6) {
                    Image(systemName: settings.hasStoredAPIKey ? "checkmark.shield.fill" : "exclamationmark.shield")
                        .foregroundStyle(settings.hasStoredAPIKey ? .green : .orange)
                    Text(keyMessage ?? (settings.hasStoredAPIKey ? "API key saved privately on this Mac." : "No API key saved yet."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Model") {
                Picker("Preset", selection: $settings.presetID) {
                    ForEach(ModelPreset.all) { preset in
                        Text(preset.badge.map { "\(preset.name) · \($0)" } ?? preset.name).tag(preset.id)
                    }
                }
                .onChange(of: settings.presetID) { _, newValue in
                    settings.apply(preset: ModelPreset.preset(id: newValue))
                }
                TextField("Model ID", text: $settings.modelID)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Text("The preset fills the model ID. Pick “Custom” to use any OpenAI-compatible provider with your own base URL and model.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Provider recipes") {
                RecipeRow(name: "OpenRouter (default)", value: "https://openrouter.ai/api/v1")
                RecipeRow(name: "Gemini (OpenAI-compatible)", value: "https://generativelanguage.googleapis.com/v1beta/openai")
                RecipeRow(name: "DeepSeek", value: "https://api.deepseek.com/v1")
                Text("Gemini and DeepSeek keys go under Custom + the base URL above + a model ID from that provider. Computer use needs image input: pick a vision-capable model. DeepSeek's text-only models cannot see the screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("On-device model (free)") {
                Toggle("Prefer Apple's on-device model", isOn: $settings.useLocalModel)
                Text("Status: \(LocalFoundationModelClient.availabilityDescription). It runs on this Mac with no API key and no cost. If it fails or cannot handle the task, Skydeck falls back to the providers above.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Fallback providers") {
                ForEach($settings.fallbacks) { $config in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Toggle(config.provider.title, isOn: $config.enabled)
                                .toggleStyle(.checkbox)
                            Spacer()
                            Image(systemName: settings.hasFallbackAPIKey(config.provider) ? "checkmark.shield.fill" : "key.slash")
                                .foregroundStyle(settings.hasFallbackAPIKey(config.provider) ? .green : .secondary)
                        }
                        HStack(spacing: 6) {
                            SecureField("Paste \(config.provider.title) API key", text: fallbackKeyBinding(for: config.provider))
                                .textFieldStyle(.roundedBorder)
                            Button("Save") {
                                settings.setFallbackAPIKey(config.provider, fallbackKeyDrafts[config.provider.rawValue] ?? "")
                                fallbackKeyDrafts[config.provider.rawValue] = ""
                            }
                            .disabled((fallbackKeyDrafts[config.provider.rawValue] ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
                            Button("Clear") {
                                settings.setFallbackAPIKey(config.provider, nil)
                            }
                            .disabled(!settings.hasFallbackAPIKey(config.provider))
                        }
                        TextField("Vision model ID", text: $config.modelID)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    .padding(.vertical, 2)
                }
                Text("When the primary provider is rate-limited, out of credits or down, Skydeck retries the same request on the next enabled provider that has a key. Endpoints: Gemini \(FallbackProvider.gemini.defaultBaseURL), Mistral \(FallbackProvider.mistral.defaultBaseURL). Keys go into the same private credential file, never UserDefaults.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Usage") {
                if let usage = settings.lastFreeTierUsage {
                    LabeledContent("Daily free requests") {
                        Text("\(usage.used)/\(usage.limit) used · \(usage.remaining ?? max(usage.limit - usage.used, 0)) left")
                            .monospacedDigit()
                    }
                    ProgressView(
                        value: Double(usage.used),
                        total: Double(max(usage.limit, 1))
                    )
                    if let requests = usage.rateLimitRequests, let interval = usage.rateLimitInterval {
                        LabeledContent("Rate limit") {
                            Text("\(requests) requests / \(interval)")
                                .monospacedDigit()
                        }
                    }
                    LabeledContent("Spending") {
                        Text(spendingText(usage))
                            .monospacedDigit()
                    }
                } else {
                    Text("Daily free-tier counter hasn't been fetched yet. The local count is \(settings.dailyRequestCount)/\(settings.dailyRequestLimit).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let message = settings.freeTierProbeMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
                HStack {
                    Button("Refresh from OpenRouter") {
                        state.refreshFreeTierUsage(force: true)
                    }
                    .disabled(!settings.hasStoredAPIKey || settings.keyEndpoint == nil)
                    Spacer()
                    Text("\(settings.sessionRequests) req · \(settings.sessionTokens) tok this session")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func fallbackKeyBinding(for provider: FallbackProvider) -> Binding<String> {
        Binding(
            get: { fallbackKeyDrafts[provider.rawValue] ?? "" },
            set: { fallbackKeyDrafts[provider.rawValue] = $0 }
        )
    }

    /// Spending and credits, shown apart from the daily free-request counter.
    private func spendingText(_ usage: FreeTierUsage) -> String {
        let spent = usage.spendUSD.map { String(format: "$%.2f", $0) } ?? "–"
        if let left = usage.creditRemaining {
            return "\(spent) · \(String(format: "$%.2f", left)) credit left"
        }
        if let limit = usage.creditLimit {
            return "\(spent) of \(String(format: "$%.2f", limit))"
        }
        return "\(spent) · no credit limit"
    }
}

private struct RecipeRow: View {
    let name: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name)
                .font(.caption)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Capture

private struct CaptureSettingsView: View {
    @Bindable var settings: SettingsStore

    var body: some View {
        Form {
            Section("Screen observation") {
                LabeledSlider(
                    title: "Max frames per second",
                    value: $settings.framesPerSecond,
                    range: 0.5...2.0,
                    step: 0.25,
                    format: "%.2f FPS"
                )
                Text("Observations are capped at this rate while a task is active. ScreenCaptureKit captures on demand, after each action.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledSlider(
                    title: "JPEG quality",
                    value: $settings.jpegQuality,
                    range: 0.2...0.9,
                    step: 0.05,
                    format: "%.2f"
                )
                Stepper("Max image width: \(settings.maxImageWidth) px", value: $settings.maxImageWidth, in: 512...1920, step: 64)
                LabeledSlider(
                    title: "Change threshold",
                    value: $settings.changeThreshold,
                    range: 0...0.1,
                    step: 0.005,
                    format: "%.3f"
                )
                Text("Frames whose mean pixel change is below this are not sent again. 0 sends every frame; 0.015 ignores cursor blinks and small repaints.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Privacy") {
                Text("Frames are downscaled, JPEG-compressed in memory and sent only to the provider you configured. Skydeck never writes screenshots to disk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Behavior

private struct BehaviorSettingsView: View {
    @Bindable var settings: SettingsStore
    let state: AppState

    var body: some View {
        Form {
            Section("Voice") {
                Toggle("Always listen hands-free (no button needed)", isOn: $settings.alwaysListen)
                    .onChange(of: settings.alwaysListen) { _, _ in
                        state.applyAlwaysListenSetting()
                    }
                Toggle("Only respond to “Skydeck” in background", isOn: $settings.requireWakeWord)
                Toggle("Prefer on-device recognition", isOn: $settings.preferOnDevice)
                    .onChange(of: settings.preferOnDevice) { _, _ in
                        state.applyPreferOnDeviceSetting()
                    }
                Text("With always-listen on, Skydeck keeps the microphone open. When “Only respond to Skydeck” is on, it acts only on sentences that start with “Skydeck” (a bare “Skydeck” opens the bar for dictation). Safety stops, approval answers and “resume” still work without it. Turn the strictness off to let clear imperative commands run without the wake word. Speech is never saved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if state.voice.isListening {
                    HStack(spacing: 6) {
                        Circle().fill(.green).frame(width: 6, height: 6)
                        Text(state.voiceMode == .direct ? "Listening now (direct dictation)" : "Listening now hands-free")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Acting") {
                Picker("Cursor motion", selection: $settings.cursorMotion) {
                    ForEach(CursorMotion.allCases) { motion in
                        Text(motion.title).tag(motion)
                    }
                }
                LabeledSlider(
                    title: "Cursor speed",
                    value: $settings.cursorSpeed,
                    range: 0.25...2.0,
                    step: 0.05,
                    format: "%.2fx"
                )
                Stepper("Max steps per run: \(settings.maxSteps)", value: $settings.maxSteps, in: 5...300, step: 5)
                Toggle("Include Accessibility element map", isOn: $settings.includeAccessibility)
                Text("Element IDs let the model click controls reliably instead of guessing coordinates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Custom instructions") {
                TextEditor(text: $settings.customInstructions)
                    .font(.system(size: 11, design: .rounded))
                    .frame(minHeight: 70)
                    .overlay(alignment: .topLeading) {
                        if settings.customInstructions.isEmpty {
                            Text("E.g. “Prefer keyboard shortcuts. Never open Terminal. Ask before touching my email.”")
                                .font(.system(size: 11, design: .rounded))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                    }
                Text("Appended to the agent's system prompt on every run.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Safety gates") {
                Toggle("Confirm destructive clicks", isOn: $settings.confirmDestructive)
                Toggle("Require approval for shell commands", isOn: $settings.requireShellApproval)
                Toggle("Ping when approval is needed", isOn: $settings.approvalSound)
                Text("Approvals can be answered by voice (“approve” / “deny”) or with the buttons. Double-tap Esc within one second to abort. Moving the mouse or typing pauses the run (Resume / Stop appear in the bar); the mouse watch is suspended while an approval card is up. These gates add a second, explicit confirmation before irreversible actions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Permissions

private struct PermissionsSettingsView: View {
    let state: AppState

    var body: some View {
        Form {
            Section("Required macOS permissions") {
                ForEach(state.permissions) { permission in
                    HStack(spacing: 8) {
                        Image(systemName: permission.granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(permission.granted ? .green : .red)
                        Text(permission.title)
                        Spacer()
                        Button("Open Settings") {
                            openPrivacyPane(permission.pane)
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("Request access") {
                HStack {
                    Button("Screen Recording") {
                        _ = ScreenStreamer.ensurePermission()
                    }
                    Button("Accessibility") {
                        _ = AccessibilityExecutor.hasAccessibilityPermission(promptIfNeeded: true)
                    }
                    Button("Microphone + Speech") {
                        Task {
                            _ = await state.voice.requestPermissions()
                            state.voicePermissionsChanged()
                        }
                    }
                }
                .controlSize(.small)
            }

            Section {
                Text("The first screen capture triggers a Screen Recording prompt; global keystrokes and clicks need Accessibility; dictation needs Microphone and Speech Recognition. macOS may require a relaunch after granting access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

func openPrivacyPane(_ pane: String) {
    guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else { return }
    NSWorkspace.shared.open(url)
}

// MARK: - Shared control

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: step)
        }
    }
}

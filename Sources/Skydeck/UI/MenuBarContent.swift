import SwiftUI

/// Content of the menu-bar popover: quick actions, live status and settings.
struct MenuBarContent: View {
    let state: AppState


    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.cyan)
                Text("Skydeck")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                Spacer()
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
            }

            Text(statusText)
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(.secondary)

            Divider()

            Button {
                state.userOpenedCommandBar()
            } label: {
                Label("Open Command Bar", systemImage: "command")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(" ", modifiers: .control)

            if state.isAgentRunning {
                Button {
                    state.abortAgent()
                } label: {
                    Label("Stop Agent", systemImage: "stop.fill")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }

            Button {
                state.openSettings()
            } label: {
                Label("Settings…", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            HStack(spacing: 6) {
                Chip(text: modelLabel, color: .cyan, systemImage: "cpu")
                Spacer()
                Text("\(state.settings.sessionTokens) tok")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            Divider()

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Label("Quit Skydeck", systemImage: "power")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("q", modifiers: .command)
        }
        .padding(12)
        .frame(width: 250)
    }

    private var statusText: String {
        if state.isAgentRunning {
            return "Working · step \(state.agent?.step ?? 0) · \(String(format: "%.2f", state.settings.framesPerSecond)) FPS"
        }
        if state.voice.isListening && state.voiceMode == .wake {
            return state.settings.requireWakeWord
                ? "Listening hands-free · say “Skydeck, …”"
                : "Listening hands-free · say “open WhatsApp” or “Skydeck, …”"
        }
        if let summary = state.agent?.lastSummary {
            return summary
        }
        return "Ready · just say “open WhatsApp” or press ⌃Space"
    }

    private var statusColor: Color {
        if state.pendingApproval != nil { return .orange }
        if state.isAgentRunning { return .green }
        if case .failed = state.agent?.status { return .red }
        if state.voice.isListening { return .red }
        return .secondary
    }

    private var modelLabel: String {
        let preset = ModelPreset.preset(id: state.settings.presetID)
        if preset.tier == .custom {
            return state.settings.modelID.isEmpty ? "Custom" : String(state.settings.modelID.prefix(24))
        }
        return preset.name
    }
}

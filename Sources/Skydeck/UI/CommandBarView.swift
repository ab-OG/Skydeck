import SwiftUI

/// The floating command bar: text or hands-free voice input, live run status,
/// approval cards, API-key onboarding and a one-line activity preview.
struct CommandBarView: View {
    let state: AppState

    @State private var draft = ""
    @State private var keyDraft = ""
    @State private var permissionTick = 0
    @FocusState private var inputFocused: Bool

    private var agent: AgentLoop? { state.agent }
    private var isRunning: Bool { agent?.isRunning == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            inputRow
            contentArea
            footer
        }
        .padding(16)
        .frame(width: 720, height: 240, alignment: .topLeading)
        .background(background)
        .onAppear {
            inputFocused = true
            permissionTick += 1
        }
        .onChange(of: state.commandBarFocusTick) { _, _ in inputFocused = true }
        .onChange(of: state.voice.transcript) { _, newValue in
            // Only mirror live speech into the text field when the user is
            // dictating directly. In background wake mode the mic hears the
            // room; random speech must never appear in (or submit from) the bar.
            if state.voice.isListening && state.voiceMode == .direct {
                draft = newValue
            }
        }
        .onChange(of: missingPermissions.map(\.id)) { _, _ in
            state.voicePermissionsChanged()
        }
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in
            // Pick up permissions the user toggled in System Settings without
            // needing to reopen the bar.
            if !missingPermissions.isEmpty { permissionTick += 1 }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.cyan)
                Text("SKYDECK")
                    .font(.system(size: 11, weight: .black, design: .rounded))
                    .tracking(1.8)
                    .foregroundStyle(.primary)
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .help("Drag to move the command bar")
            statusPill
            Spacer(minLength: 8)
            providerChip
            modelChip
            usageChip
            spendChip
            Button {
                state.openSettings()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Open Settings")
            Button {
                state.dismissCommandBar()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Close (⌃Space)")
        }
    }

    private var statusPill: some View {
        let (text, color): (String, Color) = {
            if agent?.pendingApproval != nil { return ("NEEDS APPROVAL", .orange) }
            if agent?.isPaused == true { return ("PAUSED", .yellow) }
            if isRunning { return ("WORKING · STEP \(agent?.step ?? 0)", .green) }
            if case .failed = agent?.status { return ("ERROR", .red) }
            if state.voice.isListening && state.voiceMode == .direct { return ("LISTENING", .red) }
            if state.voice.isListening && state.voiceMode == .wake { return ("HANDS-FREE", .orange) }
            if agent?.lastSummary != nil { return ("DONE", .cyan) }
            return ("READY", .secondary)
        }()
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .shadow(color: color.opacity(0.8), radius: 3)
            Text(text)
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.12)))
        .overlay(Capsule().strokeBorder(color.opacity(0.25), lineWidth: 0.5))
    }

    private var modelChip: some View {
        let preset = ModelPreset.preset(id: state.settings.presetID)
        let label = preset.tier == .custom
            ? (state.settings.modelID.isEmpty ? "Custom" : String(state.settings.modelID.prefix(30)))
            : preset.name
        return Chip(text: label, color: .cyan, systemImage: "cpu")
            .help(state.settings.modelID)
    }

    private var usageChip: some View {
        let used = state.settings.lastFreeTierUsage?.used ?? state.settings.dailyRequestCount
        let limit = state.settings.lastFreeTierUsage?.limit ?? state.settings.dailyRequestLimit
        let remaining = max(limit - used, 0)
        let color: Color = remaining == 0 ? .red : (remaining < max(limit / 5, 1) ? .orange : .green)
        return Chip(text: "\(remaining)/\(limit) today", color: color, systemImage: "bolt.horizontal")
            .help("Free requests left today" + rateLimitSuffix)
    }

    private var rateLimitSuffix: String {
        guard let usage = state.settings.lastFreeTierUsage,
              let requests = usage.rateLimitRequests,
              let interval = usage.rateLimitInterval else { return "" }
        return " · provider rate limit \(requests) requests/\(interval)"
    }

    private var providerChip: some View {
        Chip(text: state.activeProviderName, color: .purple, systemImage: "network")
            .help("Provider that answered the last request")
    }

    private var spendChip: some View {
        Group {
            if let spend = state.settings.lastFreeTierUsage?.spendUSD {
                Chip(text: String(format: "$%.2f", spend), color: .green, systemImage: "dollarsign.circle")
                    .help(spendHelp)
            }
        }
    }

    private var spendHelp: String {
        guard let usage = state.settings.lastFreeTierUsage else { return "Account spending" }
        let spent = String(format: "$%.2f", usage.spendUSD ?? 0)
        if let left = usage.creditRemaining {
            return "Spent \(spent) · \(String(format: "$%.2f", left)) credit left"
        }
        if let limit = usage.creditLimit {
            return "Spent \(spent) of \(String(format: "$%.2f", limit))"
        }
        return "Spent \(spent) · no credit limit set"
    }

    // MARK: Input

    private var inputRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.cyan.opacity(0.8))

            TextField(inputPlaceholder, text: $draft)
            .textFieldStyle(.plain)
            .font(.system(size: 16, weight: .medium, design: .rounded))
            .focused($inputFocused)
            .onSubmit(submit)

            if state.voice.isListening {
                let direct = state.voiceMode == .direct
                let tint: Color = direct ? .red : .orange
                HStack(spacing: 4) {
                    Circle().fill(tint).frame(width: 6, height: 6)
                    Text(direct ? "LISTENING" : "HANDS-FREE")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(tint)
                }
                .transition(.opacity)
                .help(direct
                    ? "Speak normally — your sentence runs automatically when you pause."
                    : "Just say what you want, e.g. “open WhatsApp” or “reply to mom”. Starting with “Skydeck” also works; click the mic or press ⌥Space to dictate here.")
            }

            micButton

            if isRunning {
                if state.isAgentPaused {
                    Button("Resume") { state.resumeAgent() }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .controlSize(.small)
                    Button("Stop") { state.abortAgent() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Button("Steer") { submit() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Stop") { state.abortAgent() }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                }
            } else {
                Button("Run") { submit() }
                    .buttonStyle(.borderedProminent)
                    .tint(.cyan)
                    .controlSize(.small)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.black.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
                )
        )
    }

    private var micButton: some View {
        Button {
            Task { await state.toggleVoiceMode() }
        } label: {
            Image(systemName: state.voice.isListening ? "mic.fill" : "mic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(state.voice.isListening ? .red : .secondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(state.voice.isListening ? .red.opacity(0.15) : .white.opacity(0.04))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(micHelp)
    }

    // MARK: Content area

    @ViewBuilder
    private var contentArea: some View {
        if let approval = agent?.pendingApproval {
            approvalCard(approval)
        } else if isRunning, let entry = agent?.timeline.last {
            activityRow(entry)
        } else if let feedback = state.quickFeedback, !isRunning {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(feedback)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !missingPermissions.isEmpty {
            VStack(spacing: 6) {
                permissionsCard
                    .id(permissionTick)
                if !state.canRunAgent {
                    apiKeyCard
                }
            }
        } else if !state.canRunAgent {
            apiKeyCard
        } else if let summary = agent?.lastSummary, !isRunning {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.cyan)
                Text(summary)
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let entry = agent?.timeline.last {
            activityRow(entry)
        } else {
            Text("Try saying “open WhatsApp” or “Skydeck, search for tacos” — or type a request. Say “stop” to cancel.")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.tertiary)
        }
    }

    private var inputPlaceholder: String {
        if state.voice.isListening {
            if state.voiceMode == .direct {
                return state.voice.transcript.isEmpty ? "Listening… speak your command" : state.voice.transcript
            }
            return "Say “open WhatsApp” or “Skydeck, reply to mom” — or type…"
        }
        return isRunning ? "Steer Skydeck…" : "Tell Skydeck what to do…"
    }

    private var micHelp: String {
        if state.voice.isListening {
            if state.voiceMode == .direct {
                return state.settings.alwaysListen
                    ? "Switch back to hands-free background listening"
                    : "Stop listening"
            }
            return "Dictate here while the bar is open (Esc returns to hands-free listening)"
        }
        return "Start hands-free voice mode: click once, then just speak"
    }

    private var missingPermissions: [PermissionStatus] {
        state.permissions.filter { !$0.granted }
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(.orange)
                Text("Finish setup")
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                if !state.hasRequiredPermissions {
                    Text("needed for vision tasks — “open WhatsApp” and web search work without it")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("\(missingPermissions.count) missing")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 12, alignment: .leading),
                    GridItem(.flexible(), spacing: 12, alignment: .leading)
                ],
                alignment: .leading,
                spacing: 4
            ) {
                ForEach(missingPermissions) { permission in
                    HStack(spacing: 5) {
                        Circle().fill(.orange).frame(width: 5, height: 5)
                        Text(permission.title)
                            .font(.system(size: 10.5, design: .rounded))
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Button("Grant") { request(permission) }
                            .controlSize(.mini)
                        Button("Settings") { openPrivacyPane(permission.pane) }
                            .controlSize(.mini)
                    }
                }
            }
            HStack(spacing: 6) {
                Text("After granting, relaunch Skydeck if macOS asks.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Relaunch") { state.relaunchApp() }
                    .controlSize(.mini)
                    .help("Quit and reopen Skydeck to apply newly granted permissions")
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.orange.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.orange.opacity(0.22), lineWidth: 0.5)
                )
        )
    }

    private func request(_ permission: PermissionStatus) {
        switch permission.id {
        case "screen":
            _ = ScreenStreamer.ensurePermission()
        case "accessibility":
            _ = AccessibilityExecutor.hasAccessibilityPermission(promptIfNeeded: true)
        case "microphone", "speech":
            Task {
                _ = await state.voice.requestPermissions()
                state.voicePermissionsChanged()
            }
        default:
            openPrivacyPane(permission.pane)
        }
        permissionTick += 1
    }

    private var apiKeyCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill")
                    .foregroundStyle(.yellow)
                Text("Add your API key")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                Spacer()
                Button("Get a free OpenRouter key") {
                    if let url = URL(string: "https://openrouter.ai/keys") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
            HStack(spacing: 8) {
                SecureField("sk-or-v1-… (saved privately for this user)", text: $keyDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .onSubmit {
                        state.saveAPIKey(keyDraft)
                        keyDraft = ""
                    }
                Button("Save") {
                    state.saveAPIKey(keyDraft)
                    keyDraft = ""
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
                .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let error = state.settings.lastCredentialError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else {
                Text("You only need to paste it once — future updates keep it. OpenRouter is the default and has free vision models. Gemini or DeepSeek keys work too: Settings → Models → Custom with an OpenAI-compatible base URL and a vision-capable model ID.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.yellow.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.yellow.opacity(0.22), lineWidth: 0.5)
                )
        )
    }

    private func approvalCard(_ approval: ApprovalRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                Text("Approval needed")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.orange)
                Spacer()
                Button("Deny") { state.resolveApproval(false) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Approve") { state.resolveApproval(true) }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)
            }
            Text(approval.reason)
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(approval.detail)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.8))
                .lineLimit(6)
                .textSelection(.enabled)
            Text("Say “approve” or “deny”, or use the buttons.")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(.tertiary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.orange.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.orange.opacity(0.25), lineWidth: 0.5)
                )
        )
    }

    private func activityRow(_ entry: TimelineEntry) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon(for: entry.kind))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color(for: entry.kind))
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .lineLimit(1)
                if let detail = entry.detail {
                    Text(detail)
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
    }

    private func icon(for kind: TimelineEntry.Kind) -> String {
        switch kind {
        case .goal: return "target"
        case .steer: return "arrow.turn.up.right"
        case .thought: return "brain"
        case .action: return "cursorarrow.click"
        case .approval: return "hand.raised"
        case .success: return "checkmark.seal"
        case .error: return "exclamationmark.triangle"
        case .info: return "info.circle"
        }
    }

    private func color(for kind: TimelineEntry.Kind) -> Color {
        switch kind {
        case .goal: return .cyan
        case .steer: return .purple
        case .thought: return .secondary
        case .action: return .green
        case .approval: return .orange
        case .success: return .cyan
        case .error: return .red
        case .info: return .secondary
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if let alertMessage = state.alertMessage {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.orange)
                    Text(alertMessage)
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Button {
                        state.alertMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text("Just say “open WhatsApp” · ⌃Space bar · ⌥Space dictate · double-Esc stops, mouse or typing pauses")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Text("\(state.settings.sessionTokens) tok · \(state.settings.sessionRequests) req")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: Background

    private var background: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.35), .cyan.opacity(0.28), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        }
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
    }

    private func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        state.submit(text)
        draft = ""
    }
}

/// Small rounded label used in the header.
struct Chip: View {
    var text: String
    var color: Color = .secondary
    var systemImage: String?

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 8, weight: .bold))
            }
            Text(text)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.1)))
        .overlay(Capsule().strokeBorder(color.opacity(0.2), lineWidth: 0.5))
    }
}

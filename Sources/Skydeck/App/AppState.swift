import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import Observation
import Speech

/// How the microphone is currently being used.
/// - `off`: not listening.
/// - `wake`: background listening; an utterance must start with "Skydeck".
/// - `direct`: listening without a wake word (mic button / ⌥Space / bare wake word).
enum VoiceMode: Equatable, Sendable {
    case off
    case wake
    case direct
}

/// Owns the running system and wires the agent loop to real capture, input,
/// overlay, hotkeys and the command bar. All state is main-actor isolated;
/// only the network hop is async and off the main thread.
@MainActor
@Observable
final class AppState {
    let settings: SettingsStore
    let streamer = ScreenStreamer()
    let executor = AccessibilityExecutor()
    let overlay = OverlayWindow()
    let voice = VoiceController()
    let hotkey = HotkeyAndKillSwitch.shared

    private(set) var agent: AgentLoop?

    @ObservationIgnored var onRequestCommandBar: (() -> Void)?
    @ObservationIgnored var onToggleCommandBar: (() -> Void)?
    @ObservationIgnored var onOpenSettings: (() -> Void)?
    @ObservationIgnored var onHideCommandBar: (() -> Void)?
    @ObservationIgnored var onAgentStarted: (() -> Void)?
    @ObservationIgnored var onHideCommandBarPassively: (() -> Void)?
    @ObservationIgnored var onApprovalResolved: (() -> Void)?
    @ObservationIgnored private var client = OpenRouterClient()
    @ObservationIgnored private let providerRotation = ProviderRotation()
    @ObservationIgnored private var lastFreeTierProbe = Date.distantPast

    var isCommandBarVisible = false
    var commandBarFocusTick = 0
    var alertMessage: String?
    /// Confirmation for deterministic local commands ("Opened WhatsApp").
    var quickFeedback: String?
    /// Current microphone mode: wake-word background listening or direct.
    var voiceMode: VoiceMode = .off

    @ObservationIgnored private var quickTask: Task<Void, Never>?
    @ObservationIgnored private var quickGeneration = 0
    /// App opened by the last quick command. A follow-up sentence within a
    /// few seconds ("text Alex" after "open WhatsApp") continues in it
    /// instead of starting over with no context.
    @ObservationIgnored private var continuationApp: String?
    @ObservationIgnored private var continuationAt = Date.distantPast
    @ObservationIgnored private var lastWakeHintAt = Date.distantPast

    init(settings: SettingsStore = .shared) {
        self.settings = settings
    }

    /// Second-phase init: the agent's closures capture `self`, so it cannot be
    /// built inside `init`.
    func bootstrap() {
        guard agent == nil else { return }
        overlay.state.lifetime = 60
        voice.onError = { [weak self] message in
            guard let self else { return }
            SkydeckLog.error("voice stopped with error: \(message)")
            self.voiceMode = .off
            self.alertMessage = message
            self.onRequestCommandBar?()
        }
        voice.onUtterance = { [weak self] text in
            self?.handleVoiceUtterance(text)
        }
        hotkey.onToggleCommandBar = { [weak self] in
            self?.handleToggleCommandBar()
        }
        hotkey.onToggleVoiceMode = { [weak self] in
            self?.handleVoiceHotkey()
        }
        hotkey.onAbort = { [weak self] in
            self?.abortAgent()
        }
        hotkey.onTakeover = { [weak self] in
            self?.pauseAgent()
        }
        hotkey.start()

        let dependencies = AgentLoop.Dependencies(
            settings: settings,
            apiKeyProvider: { [weak self] in self?.settings.apiKey },
            makeClient: { [weak self] in
                guard let self else { return OpenRouterClient() }
                return self.makeAgentClient()
            },
            observe: { [weak self] force in
                guard let self else { throw AgentLoopError.noScreenshot }
                return try await self.observe(force: force)
            },
            execute: { [weak self] action, context in
                guard let self else { throw AgentLoopError.noScreenshot }
                return try await self.execute(action, context: context)
            },
            onUsage: { [weak self] _, _ in
                self?.settings.markAPIKeyConfigured()
                self?.refreshFreeTierUsage()
            },
            onFinished: { [weak self] _ in
                self?.refreshFreeTierUsage(force: true)
            },
            onRunEnded: { [weak self] in
                guard let self else { return }
                self.hotkey.disarmAfterRun()
                SkydeckLog.info("agent run ended")
                self.onRequestCommandBar?()
            },
            onApprovalRequested: { [weak self] in
                self?.playApprovalPing()
                self?.onRequestCommandBar?()
            },
            onApprovalStateChanged: { [weak self] pending in
                // While the approval card is up, pointer movement toward its
                // buttons must not trip the mouse kill switch.
                self?.hotkey.setApprovalPending(pending)
            }
        )
        agent = AgentLoop(dependencies: dependencies)
        // Deliberately no free-tier probe here: it needs the API key, and a
        // file read at launch is cheap and silent.
        SkydeckLog.info("bootstrap complete alwaysListen=\(settings.alwaysListen)")

        // Hands-free from launch: listen in the background for "Skydeck …".
        // Only starts when permissions are already granted, so launch never
        // triggers a TCC prompt.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.startWakeListeningIfNeeded()
        }
    }

    // MARK: Command bar

    func handleToggleCommandBar() {
        if isCommandBarVisible {
            dismissCommandBar()
        } else {
            userOpenedCommandBar()
        }
    }

    func toggleCommandBar() {
        handleToggleCommandBar()
    }

    /// Opens the bar because the user asked for it (⌃Space, menu item, wake
    /// word). If background wake-word listening is active, switch to direct
    /// dictation so the next sentence runs without repeating "Skydeck".
    func userOpenedCommandBar() {
        onRequestCommandBar?()
        if voice.isListening && voiceMode == .wake {
            voiceMode = .direct
            SkydeckLog.info("voice mode -> direct (bar opened)")
        }
    }

    /// Shows the bar without changing microphone mode (agent events, errors).
    func openCommandBar() {
        onRequestCommandBar?()
    }

    func openSettings() {
        onOpenSettings?()
    }

    func commandBarDidShow() {
        commandBarFocusTick += 1
    }

    func dismissCommandBar() {
        onHideCommandBar?()
    }

    // MARK: Run control

    /// Entry point for typed and spoken commands. Local "open WhatsApp" /
    /// "search for …" commands run immediately without the vision model;
    /// everything else goes to the agent loop.
    func submit(_ raw: String) {
        let wake = QuickCommandParser.stripWakeWord(raw)
        let text = (wake.hadWakeWord ? wake.text : raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let agent else { return }
        if text.isEmpty {
            if wake.hadWakeWord { openCommandBar() }
            return
        }
        SkydeckLog.info("submit chars=\(text.count) via=\(wake.hadWakeWord ? "wake" : "direct")")

        if QuickCommandParser.isStop(text) {
            abortAgent()
            return
        }
        if agent.isRunning {
            if agent.isPaused {
                if Self.isResumePhrase(text) {
                    resumeAgent()
                    return
                }
                agent.steer(text)
                resumeAgent()
                return
            }
            agent.steer(text)
            return
        }
        if let plan = QuickCommandParser.parse(text),
           plan.steps.allSatisfy({ AppLauncher.canResolve($0) }) {
            executeQuickPlan(plan)
            return
        }
        if let appName = takeContinuationApp(for: text) {
            runAgent(text, inApp: appName)
            return
        }
        runAgent(text)
    }

    private func runAgent(_ text: String, inApp appName: String? = nil) {
        guard let agent, !agent.isRunning else { return }
        let missing = missingPermissions()
        if !missing.isEmpty {
            _ = ScreenStreamer.ensurePermission()
            _ = AccessibilityExecutor.hasAccessibilityPermission(promptIfNeeded: true)
            alertMessage = "Grant \(missing.joined(separator: " and ")) in System Settings → Privacy & Security (Settings → Permissions deep-links each pane). macOS may need Skydeck relaunched afterwards."
            onRequestCommandBar?()
            return
        }

        // Read the key lazily, only when a model-backed run is actually
        // requested, so clicking "Open WhatsApp" works with no key at all.
        settings.prepareForCredentialRead()
        let storedKey = settings.apiKey
        if let key = storedKey, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.markAPIKeyConfigured()
        } else if settings.hasEnabledFallbackKey
            || (settings.useLocalModel && LocalFoundationModelClient.isAvailable) {
            // No primary key, but a fallback provider or the free on-device
            // model can run the task.
        } else {
            if let credentialProblem = settings.lastCredentialError {
                alertMessage = "The saved key file could not be read (\(credentialProblem)). Paste your API key again above. “Open app” and “search” commands work without a key."
                SkydeckLog.error("credential read failed: \(credentialProblem)")
            } else {
                settings.markAPIKeyMissing()
                alertMessage = "Add your OpenRouter API key to run this task. “Open app” and “search” commands work without one."
            }
            onRequestCommandBar?()
            return
        }

        alertMessage = nil
        quickFeedback = nil
        hotkey.armForRun()
        overlay.clear()
        activeProviderName = settings.useLocalModel && LocalFoundationModelClient.isAvailable
            ? LocalFoundationModelClient.providerName
            : Self.providerLabel(for: settings.baseURL)
        // Give the model the app context so "text Alex" right after
        // "open WhatsApp" knows where it is meant to happen.
        let goal: String
        if let appName, !appName.isEmpty {
            goal = "In \(appName): \(text)"
        } else {
            goal = text
        }
        agent.start(goal: goal)
        onAgentStarted?()
        returnVoiceToBackground(reason: "agent started")
        SkydeckLog.info("agent started chars=\(goal.count) model=\(settings.modelID)")
    }

    /// Primary provider first, then every enabled fallback that has a key.
    /// The rotation makes the last working one sticky and skips recent failures.
    private func makeAgentClient() -> any LLMClient {
        let report: @Sendable (String) -> Void = { [weak self] name in
            Task { @MainActor in
                self?.providerDidAnswer(name)
            }
        }
        var slots: [ProviderSlot] = []
        // A free model with an exhausted authoritative daily counter would
        // only produce a 429; leave it out until the day rolls over. Paid
        // models are unaffected (their limit is credits, handled by cooldown).
        let isFreePrimary = settings.modelID.hasSuffix(":free") || settings.modelID == "openrouter/free"
        let freeRemaining = settings.lastFreeTierUsage.map { $0.remaining ?? max($0.limit - $0.used, 0) }
        let primaryExhausted = isFreePrimary && (freeRemaining ?? 1) <= 0
        if !primaryExhausted,
           let endpoint = settings.chatEndpoint,
           let key = settings.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            slots.append(ProviderSlot(
                name: Self.providerLabel(for: settings.baseURL),
                endpoint: endpoint,
                apiKey: key,
                modelID: settings.modelID
            ))
        }
        for config in settings.fallbacks where config.enabled {
            guard let key = settings.fallbackAPIKey(config.provider)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty,
                  let endpoint = settings.fallbackEndpoint(config.provider) else { continue }
            slots.append(ProviderSlot(
                name: config.provider.title,
                endpoint: endpoint,
                apiKey: key,
                modelID: config.modelID
            ))
        }
        let localAvailable = settings.useLocalModel && LocalFoundationModelClient.isAvailable
        guard !slots.isEmpty else {
            if localAvailable {
                return LocalFoundationModelClient(fallback: nil, onProviderChange: report)
            }
            return OpenRouterClient()
        }
        let http = FallbackLLMClient(
            slots: slots,
            rotation: providerRotation,
            onProviderChange: report
        )
        if localAvailable {
            return LocalFoundationModelClient(fallback: http, onProviderChange: report)
        }
        return http
    }

    /// Friendly provider name from a base URL, for the status chip and logs.
    nonisolated static func providerLabel(for baseURL: String) -> String {
        let host = URL(string: baseURL)?.host?.lowercased() ?? ""
        if host.contains("openrouter") { return "OpenRouter" }
        if host.contains("generativelanguage") { return "Gemini" }
        if host.contains("mistral") { return "Mistral" }
        if host.contains("openai") { return "OpenAI" }
        if host.contains("deepseek") { return "DeepSeek" }
        if host.contains("localhost") || host.contains("127.0.0.1") { return "Local server" }
        return host.isEmpty ? "Primary" : host
    }

    /// Name of the provider that produced the last answer.
    private(set) var activeProviderName = "Primary"

    private func providerDidAnswer(_ name: String) {
        guard name != activeProviderName else { return }
        activeProviderName = name
        SkydeckLog.info("active provider -> \(name)")
        overlay.toast("Using \(name)")
    }

    /// True when some model can run: a provider key or the free on-device one.
    var canRunAgent: Bool {
        settings.hasAnyProviderKey
            || (settings.useLocalModel && LocalFoundationModelClient.isAvailable)
    }

    // MARK: Follow-up context

    private func armContinuation(appName: String) {
        continuationApp = appName
        continuationAt = Date()
    }

    /// Brief, throttled on-screen hint when a clear command was ignored only
    /// because the wake word was missing. Never shows the transcript.
    private func showWakeHintIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastWakeHintAt) > 30 else { return }
        lastWakeHintAt = now
        overlay.toast("Say “Skydeck, …” to command me")
    }

    /// Returns the app a follow-up sentence continues in, or nil when the
    /// window expired or the sentence is a fresh question unrelated to the
    /// app that was just opened. Consumes the context on use.
    private func takeContinuationApp(for text: String) -> String? {
        guard let app = continuationApp else { return nil }
        continuationApp = nil
        guard Date().timeIntervalSince(continuationAt) < 12 else { return nil }
        let firstWord = text.lowercased()
            .split(separator: " ")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .punctuationCharacters) ?? ""
        let questionStarters: Set<String> = ["what", "whats", "how", "who", "where", "when", "why", "which"]
        if questionStarters.contains(firstWord) { return nil }
        return app
    }

    // MARK: Deterministic quick commands

    private func executeQuickPlan(_ plan: QuickPlan) {
        quickGeneration += 1
        let generation = quickGeneration
        quickTask?.cancel()
        quickTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.alertMessage = nil
            self.agent?.clearFailure()
            SkydeckLog.info("quick plan steps=\(plan.steps.count) remainder=\(plan.remainder != nil)")
            for (index, step) in plan.steps.enumerated() {
                guard !Task.isCancelled, generation == self.quickGeneration else { return }
                do {
                    let message = try await self.runQuickStep(step)
                    if generation != self.quickGeneration { return }
                    self.quickFeedback = message
                    self.overlay.toast(message)
                    SkydeckLog.info("quick step ok: \(message)")
                    if case .openApp(let name) = step {
                        self.armContinuation(appName: name)
                    }
                } catch {
                    SkydeckLog.error("quick step failed: \(error.localizedDescription)")
                    self.quickFeedback = error.localizedDescription
                    self.alertMessage = error.localizedDescription
                    self.overlay.toast(error.localizedDescription)
                    self.openCommandBar()
                    return
                }
                if index < plan.steps.count - 1 {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            if let remainder = plan.remainder, !remainder.isEmpty {
                guard !Task.isCancelled, generation == self.quickGeneration else { return }
                let appName = plan.steps.compactMap { step -> String? in
                    if case .openApp(let name) = step { return name }
                    return nil
                }.last
                self.runAgent(remainder, inApp: appName)
            }
        }
    }

    private func runQuickStep(_ step: QuickCommand) async throws -> String {
        switch step {
        case .openApp(let name):
            let opened = try await AppLauncher.openApp(named: name)
            if opened.lowercased().hasPrefix("http") {
                return "Opened \(name) in the browser"
            }
            return "Opened \(opened)"
        case .openURL(let url):
            let opened = try AppLauncher.openURL(url)
            return "Opened \(opened)"
        case .search(let query):
            _ = try AppLauncher.searchWeb(query)
            return "Searching for “\(query)”"
        case .stop:
            abortAgent()
            return "Stopped"
        }
    }

    func abortAgent(reopenBar: Bool = true) {
        quickGeneration += 1
        quickTask?.cancel()
        quickTask = nil
        agent?.abort()
        overlay.clear()
        overlay.hide()
        hotkey.disarmAfterRun()
        if reopenBar { onRequestCommandBar?() }
        SkydeckLog.info("abort requested")
    }

    var isAgentPaused: Bool { agent?.isPaused == true }

    /// The user grabbed the mouse or typed while the agent was working.
    /// Pause at the next safe boundary and offer Resume / Stop.
    func pauseAgent() {
        guard let agent, agent.isRunning, !agent.isPaused else { return }
        agent.pause()
        hotkey.suspendWatches()
        onRequestCommandBar?()
    }

    /// Continues a paused run and gets the bar out of the agent's way again.
    func resumeAgent() {
        guard let agent, agent.isPaused else { return }
        agent.resume()
        hotkey.resumeWatches()
        onHideCommandBarPassively?()
    }

    /// Short spoken/typed phrases that mean "keep going" while paused.
    nonisolated static func isResumePhrase(_ raw: String) -> Bool {
        let phrase = raw.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return [
            "resume", "continue", "keep going", "go on", "carry on", "go ahead",
            "continue please", "resume please"
        ].contains(phrase)
    }

    func resolveApproval(_ approved: Bool) {
        agent?.resolveApproval(approved)
        onApprovalResolved?()
    }

    /// Audible cue when an approval card appears, so hands-free use does not
    /// require staring at the screen. Plays regardless of the frontmost app.
    private func playApprovalPing() {
        guard settings.approvalSound else { return }
        if let ping = NSSound(named: NSSound.Name("Ping")) {
            ping.play()
        } else {
            NSSound.beep()
        }
    }

    var pendingApproval: ApprovalRequest? { agent?.pendingApproval }
    var isAgentRunning: Bool { agent?.isRunning == true }

    private func missingPermissions() -> [String] {
        var missing: [String] = []
        if !CGPreflightScreenCaptureAccess() { missing.append("Screen Recording") }
        if !AccessibilityExecutor.hasAccessibilityPermission() { missing.append("Accessibility") }
        return missing
    }

    /// True when the vision agent has the two grants it needs.
    var hasRequiredPermissions: Bool { missingPermissions().isEmpty }

    /// Quits and reopens Skydeck. macOS sometimes keeps an old TCC decision
    /// for a running process, so a relaunch applies freshly granted access.
    func relaunchApp() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension.lowercased() == "app" else { return }
        SkydeckLog.info("relaunch requested")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    SkydeckLog.error("relaunch failed: \(error.localizedDescription)")
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    // MARK: Observation

    private func observe(force: Bool) async throws -> AgentLoop.AgentObservation {
        let snapshot = settings.includeAccessibility ? executor.snapshot() : nil
        // Follow the frontmost window across displays instead of always
        // capturing the main one. Falls back to the main display.
        let displayID = snapshot?.windowFrame.flatMap { displayID(containing: $0.center) }
        let frame = try await streamer.captureFrame(
            configuration: settings.captureConfiguration,
            displayID: displayID,
            force: force
        )
        return AgentLoop.AgentObservation(frame: frame, snapshot: snapshot)
    }

    private func displayID(containing point: CGPoint) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return nil }
        for id in displays where CGDisplayBounds(id).contains(point) {
            return id
        }
        return displays.first
    }

    // MARK: Execution

    private func execute(_ action: AgentAction, context: AgentLoop.ExecutionContext) async throws -> String {
        hotkey.setAgentActing(true)
        defer { hotkey.setAgentActing(false) }

        switch action {
        case .click(let elementID, let x, let y, let clickType):
            if let elementID {
                if let frame = context.snapshot?.element(id: elementID)?.frame {
                    await executor.moveCursor(to: frame.center, motion: settings.cursorMotion, speed: settings.cursorSpeed)
                }
                try executor.click(
                    elementID: elementID,
                    expectedSnapshotID: context.snapshot?.id,
                    clickType: clickType
                )
                let name = context.snapshot?.element(id: elementID)?.displayName ?? elementID
                try await settle()
                return "Clicked \(elementID) “\(name)” (\(clickType.rawValue))."
            }
            guard let geometry = context.geometry, let x, let y else {
                throw ExecutorError.invalidCoordinates
            }
            let point = geometry.globalPoint(forImageX: x, y: y)
            await executor.moveCursor(to: point, motion: settings.cursorMotion, speed: settings.cursorSpeed)
            executor.click(at: point, clickType: clickType)
            try await settle()
            return "Clicked at (\(Int(point.x)), \(Int(point.y))) (\(clickType.rawValue))."

        case .typeText(let text, let elementID):
            try await focusTargetApplication()
            try await executor.type(
                text: text,
                elementID: elementID,
                expectedSnapshotID: context.snapshot?.id,
                clickType: .single
            )
            return "Typed \(text.count) character\(text.count == 1 ? "" : "s")."

        case .pressKey(let combo):
            try await focusTargetApplication()
            try executor.pressKey(combo: combo)
            try await settle()
            return "Pressed \(combo)."

        case .scroll(let direction, let amount, let x, let y):
            var point: CGPoint?
            if let geometry = context.geometry, let x, let y {
                point = geometry.globalPoint(forImageX: x, y: y)
            }
            await executor.scroll(direction: direction, amount: amount, at: point)
            return "Scrolled \(direction.rawValue) by \(amount) px."

        case .drag(let fromX, let fromY, let toX, let toY):
            guard let geometry = context.geometry else { throw ExecutorError.invalidCoordinates }
            let from = geometry.globalPoint(forImageX: fromX, y: fromY)
            let to = geometry.globalPoint(forImageX: toX, y: toY)
            await executor.drag(from: from, to: to, motion: settings.cursorMotion, speed: settings.cursorSpeed)
            return "Dragged from (\(Int(from.x)),\(Int(from.y))) to (\(Int(to.x)),\(Int(to.y)))."

        case .wait(let seconds):
            try await Task.sleep(for: .seconds(seconds))
            return "Waited \(String(format: "%.1f", seconds))s."

        case .guideUser(let elementID, let x, let y, let label):
            if let elementID, let frame = context.snapshot?.element(id: elementID)?.frame {
                overlay.highlight(frame: frame.cgRect, label: label)
            } else if let geometry = context.geometry, let x, let y {
                let point = geometry.globalPoint(forImageX: x, y: y)
                overlay.highlight(
                    frame: CGRect(x: point.x - 30, y: point.y - 30, width: 60, height: 60),
                    label: label
                )
            } else {
                throw ExecutorError.invalidCoordinates
            }
            return "Guide drawn on screen for the user: \(label)"

        case .runShell(let command):
            let result = await ShellRunner.run(command: command)
            return result.formatted()

        case .openApp(let name):
            let opened = try await AppLauncher.openApp(named: name)
            armContinuation(appName: name)
            // openApp already waits until the app is frontmost; a short beat
            // lets its first window paint before the next screenshot.
            try await settle(350)
            if opened.lowercased().hasPrefix("http") {
                return "Opened \(name) in the default browser at \(opened)."
            }
            return "Opened \(opened) and brought it to the front."

        case .closeApp(let name):
            let closed = try await AppLauncher.closeApp(named: name)
            try await settle(250)
            return closed

        case .openURL(let url):
            let opened = try AppLauncher.openURL(url)
            try await settle(700)
            return "Opened \(opened) in the default browser."

        case .searchWeb(let query):
            let url = try AppLauncher.searchWeb(query)
            try await settle(700)
            return "Searched the web for “\(query)” (\(url))."

        case .finish:
            return "Done."
        }
    }

    /// A short beat so the UI can repaint before the next screenshot.
    private func settle(_ milliseconds: Int = 140) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
    }

    /// Keyboard events go to the key window's app, so make sure the app the
    /// agent is operating is frontmost before typing or pressing shortcuts.
    private func focusTargetApplication() async throws {
        guard let app = executor.targetApplication(), !app.isActive else { return }
        app.activate()
        try await Task.sleep(for: .milliseconds(90))
    }

    // MARK: Voice

    /// Mic button / ⌥Space: switch between direct dictation and background
    /// wake-word listening. In direct mode every finished utterance is
    /// submitted automatically — there is no Run button to press.
    func toggleVoiceMode() async {
        if voice.isListening {
            if voiceMode == .direct {
                if settings.alwaysListen {
                    voiceMode = .wake
                    SkydeckLog.info("voice mode -> wake")
                } else {
                    voice.stop()
                    voiceMode = .off
                }
            } else {
                voiceMode = .direct
                openCommandBar()
            }
            return
        }
        guard await ensureVoicePermissions() else { return }
        do {
            try voice.startContinuous(preferOnDevice: settings.preferOnDevice)
            voiceMode = .direct
            openCommandBar()
        } catch {
            voiceMode = .off
            alertMessage = error.localizedDescription
            SkydeckLog.error("voice start failed: \(error.localizedDescription)")
            openCommandBar()
        }
    }

    func stopVoice() {
        if voice.isListening {
            voice.stop()
        }
        voiceMode = .off
    }

    /// Background listening for "Skydeck …". Does nothing unless permissions
    /// are already granted, so it never triggers a prompt at launch.
    func startWakeListeningIfNeeded() {
        guard settings.alwaysListen, !voice.isListening, voice.hasPermissions else { return }
        do {
            try voice.startContinuous(preferOnDevice: settings.preferOnDevice)
            voiceMode = .wake
            SkydeckLog.info("wake listening started onDevice=\(voice.isUsingOnDevice)")
        } catch {
            voiceMode = .off
            SkydeckLog.error("wake listening failed: \(error.localizedDescription)")
        }
    }

    /// Called when the user grants microphone / speech permission.
    func voicePermissionsChanged() {
        if settings.alwaysListen {
            startWakeListeningIfNeeded()
        }
        if voice.isListening && voiceMode == .off { voiceMode = .wake }
    }

    /// Called when the user turns the "always listen" switch off.
    func applyAlwaysListenSetting() {
        if settings.alwaysListen {
            startWakeListeningIfNeeded()
        } else if voice.isListening && voiceMode == .wake {
            voice.stop()
            voiceMode = .off
        }
    }

    /// Called by the command bar controller when the user hides the bar
    /// (Esc, close button, ⌃Space). A run started from the bar is aborted so
    /// nothing keeps acting invisibly; microphone returns to wake-word mode.
    func commandBarDidHide() {
        if agent?.isRunning == true || quickTask != nil {
            abortAgent(reopenBar: false)
        }
        overlay.clear()
        overlay.hide()
        returnVoiceToBackground(reason: "bar hidden")
    }

    /// Direct dictation only makes sense while the user is looking at the
    /// bar. Once a run starts or the bar hides, go back to wake-word mode so
    /// ambient conversation is never executed.
    private func returnVoiceToBackground(reason: String) {
        guard voiceMode == .direct else { return }
        if settings.alwaysListen && voice.isListening {
            voiceMode = .wake
            SkydeckLog.info("voice mode -> wake (\(reason))")
        } else {
            voice.stop()
            voiceMode = .off
            SkydeckLog.info("voice mode -> off (\(reason))")
        }
    }

    /// Called when "Prefer on-device recognition" changes.
    func applyPreferOnDeviceSetting() {
        guard voice.isListening, voiceMode != .off else { return }
        let mode = voiceMode
        voice.stop()
        do {
            try voice.startContinuous(preferOnDevice: settings.preferOnDevice)
            voiceMode = mode
            SkydeckLog.info("voice restarted onDevice=\(voice.isUsingOnDevice)")
        } catch {
            voiceMode = .off
            SkydeckLog.error("voice restart failed: \(error.localizedDescription)")
            alertMessage = error.localizedDescription
        }
    }

    /// Words that answer a pending approval card by voice: "yes", "approve",
    /// "go ahead", "send it" … or "no", "deny", "cancel". Returns nil when the
    /// sentence is not an answer.
    nonisolated static func approvalDecision(for raw: String) -> Bool? {
        let phrase = raw.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let approve: Set<String> = [
            "yes", "yeah", "yep", "approve", "approved", "ok", "okay", "confirm",
            "go ahead", "do it", "send it", "send", "sure", "proceed"
        ]
        let deny: Set<String> = [
            "no", "nope", "deny", "denied", "cancel", "stop", "don't", "do not",
            "never mind", "nevermind", "abort"
        ]
        if approve.contains(phrase) { return true }
        if deny.contains(phrase) { return false }
        return nil
    }

    /// Short spoken corrections during a run ("no, use the other one",
    /// "actually click Send", "wait") steer the agent; general chatter does not.
    nonisolated static func looksLikeCorrection(_ raw: String) -> Bool {
        let lower = raw.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let first = lower
            .split(separator: " ")
            .first
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) } ?? ""
        let starters: Set<String> = ["no", "not", "instead", "actually", "wait", "hold", "wrong", "nevermind"]
        if starters.contains(first) { return true }
        return lower.contains(" instead")
    }

    /// A finished utterance from the recognizer. In wake mode it must start
    /// with "Skydeck" (or "Hey Skydeck"); saying just "Skydeck" opens the bar
    /// and switches to direct mode for the next sentence.
    private func handleVoiceUtterance(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // An approval card blocks the agent: answer it by voice so the run
        // never hangs waiting for a button the user cannot see.
        if pendingApproval != nil, let decision = Self.approvalDecision(for: trimmed) {
            SkydeckLog.info("voice approval: \(decision ? "approve" : "deny")")
            resolveApproval(decision)
            return
        }

        switch voiceMode {
        case .wake:
            switch Self.dispatchForBackgroundUtterance(
                trimmed,
                requireWakeWord: settings.requireWakeWord,
                isPaused: isAgentPaused,
                isRunning: isAgentRunning
            ) {
            case .openBar:
                voiceMode = .direct
                openCommandBar()
            case .submit(let text):
                submit(text)
            case .ignore:
                SkydeckLog.info("voice ignored: \(settings.requireWakeWord ? "wake word required" : "not a command")")
                // If this would have run without the wake word, teach the wake
                // word instead of ignoring it silently.
                if settings.requireWakeWord,
                   QuickCommandParser.parse(trimmed) != nil || QuickCommandParser.looksLikeCommand(trimmed) {
                    showWakeHintIfNeeded()
                }
            }
        case .direct, .off:
            submit(trimmed)
        }
    }

    /// What a background utterance should do. Pure so it is testable.
    enum VoiceDispatch: Equatable {
        /// A bare wake word: open the bar and switch to direct dictation.
        case openBar
        case submit(String)
        case ignore
    }

    nonisolated static func dispatchForBackgroundUtterance(
        _ raw: String,
        requireWakeWord: Bool,
        isPaused: Bool,
        isRunning: Bool
    ) -> VoiceDispatch {
        let stripped = QuickCommandParser.stripWakeWord(raw)
        if stripped.hadWakeWord {
            return stripped.text.isEmpty ? .openBar : .submit(stripped.text)
        }
        // These are about a session that is already active, not a new trigger:
        // a safety stop, resuming after a takeover, and a correction.
        if QuickCommandParser.isStop(raw) { return .submit(raw) }
        if isPaused && isResumePhrase(raw) { return .submit(raw) }
        if isRunning && looksLikeCorrection(raw) { return .submit(raw) }
        if requireWakeWord { return .ignore }
        if QuickCommandParser.parse(raw) != nil || QuickCommandParser.looksLikeCommand(raw) {
            return .submit(raw)
        }
        return .ignore
    }

    /// ⌥Space: one keystroke into direct voice mode, even when the bar is hidden.
    private func handleVoiceHotkey() {
        if voiceMode != .direct && !isCommandBarVisible {
            onRequestCommandBar?()
        }
        Task { await toggleVoiceMode() }
    }

    // MARK: API key

    /// Saves a key pasted into the command bar to the private credential file.
    func saveAPIKey(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.apiKey = trimmed
        alertMessage = nil
        SkydeckLog.info("api key saved")
        refreshFreeTierUsage(force: true)
    }

    private func ensureVoicePermissions() async -> Bool {
        if voice.hasPermissions { return true }
        let granted = await voice.requestPermissions()
        if !granted {
            alertMessage = "Microphone and Speech Recognition permissions are both required for dictation."
        }
        return granted
    }

    // MARK: Free-tier usage

    /// Reads OpenRouter's authoritative daily counter, throttled to once a
    /// minute unless forced. Silent when the provider is not OpenRouter.
    func refreshFreeTierUsage(force: Bool = false) {
        guard settings.hasStoredAPIKey,
              let endpoint = settings.keyEndpoint,
              let key = settings.apiKey,
              !key.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastFreeTierProbe) > 60 else { return }
        lastFreeTierProbe = now
        let client = self.client
        Task { @MainActor [weak self] in
            do {
                let usage = try await client.fetchFreeTierUsage(apiKey: key, keyEndpoint: endpoint)
                self?.settings.markAPIKeyConfigured()
                self?.settings.record(freeTier: usage)
            } catch {
                self?.settings.record(freeTierProbeFailure: error.localizedDescription)
            }
        }
    }

    // MARK: Permissions snapshot for the UI

    var permissions: [PermissionStatus] {
        [
            PermissionStatus(
                id: "screen",
                title: "Screen Recording",
                granted: CGPreflightScreenCaptureAccess(),
                pane: "Privacy_ScreenCapture"
            ),
            PermissionStatus(
                id: "accessibility",
                title: "Accessibility",
                granted: AccessibilityExecutor.hasAccessibilityPermission(promptIfNeeded: false),
                pane: "Privacy_Accessibility"
            ),
            PermissionStatus(
                id: "microphone",
                title: "Microphone",
                granted: AVAudioApplication.shared.recordPermission == .granted,
                pane: "Privacy_Microphone"
            ),
            PermissionStatus(
                id: "speech",
                title: "Speech Recognition",
                granted: SFSpeechRecognizer.authorizationStatus() == .authorized,
                pane: "Privacy_SpeechRecognition"
            )
        ]
    }
}

struct PermissionStatus: Identifiable, Sendable, Equatable {
    var id: String
    var title: String
    var granted: Bool
    var pane: String
}

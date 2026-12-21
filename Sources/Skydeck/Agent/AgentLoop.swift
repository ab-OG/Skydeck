import Foundation
import Observation

enum AgentStatus: Equatable, Sendable {
    case idle
    case running
    case failed(String)
}

enum AgentLoopError: Error, LocalizedError, Sendable {
    case noScreenshot
    case emptyGoal
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .noScreenshot:
            return "No screenshot could be captured. Check the Screen Recording permission and that a display is connected."
        case .emptyGoal:
            return "Describe what you want Skydeck to do."
        case .emptyResponse:
            return "The model returned an empty response."
        }
    }
}

/// A confirmation the agent is paused on. The UI renders it and calls
/// `resolveApproval(_:)` on the loop.
@MainActor
@Observable
final class ApprovalRequest: Identifiable {
    let id = UUID()
    let action: AgentAction
    let reason: String
    private var continuation: CheckedContinuation<Bool, Never>?
    private var resolved: Bool?

    init(action: AgentAction, reason: String) {
        self.action = action
        self.reason = reason
    }

    var actionSummary: String { action.summary }

    /// Full text shown in the approval card: the command itself for shell.
    var detail: String {
        if case .runShell(let command) = action { return command }
        return action.summary
    }

    func wait() async -> Bool {
        if let resolved { return resolved }
        return await withCheckedContinuation { continuation in
            if let resolved {
                continuation.resume(returning: resolved)
            } else {
                self.continuation = continuation
            }
        }
    }

    func resolve(_ approved: Bool) {
        resolved = approved
        continuation?.resume(returning: approved)
        continuation = nil
    }
}

/// The state machine: observe → ask the model → gate → execute → observe.
/// All side effects are injected through `Dependencies`, which keeps the loop
/// fully testable with a scripted model and no real UI automation.
@MainActor
@Observable
final class AgentLoop {
    struct AgentObservation: Sendable {
        var frame: ScreenFrame?
        var snapshot: AXSnapshot?
    }

    struct ExecutionContext: Sendable {
        var geometry: DisplayGeometry?
        var snapshot: AXSnapshot?
    }

    struct Dependencies {
        var settings: SettingsStore
        var apiKeyProvider: @MainActor () -> String?
        var makeClient: @MainActor () -> any LLMClient
        var observe: @MainActor (_ force: Bool) async throws -> AgentObservation
        var execute: @MainActor (_ action: AgentAction, _ context: ExecutionContext) async throws -> String
        var onUsage: (@MainActor (_ usage: TokenUsage, _ rateLimit: RateLimitInfo?) -> Void)?
        var onFinished: (@MainActor (_ summary: String) -> Void)?
        var onRunEnded: (@MainActor () -> Void)?
        var onApprovalRequested: (@MainActor () -> Void)?
        /// Reports when an approval becomes pending and when it is resolved,
        /// so the kill switch can pause while the user answers the card.
        var onApprovalStateChanged: (@MainActor (Bool) -> Void)? = nil
    }

    private enum ToolOutcome {
        case continueRun
        case finished
    }

    let deps: Dependencies

    private(set) var status: AgentStatus = .idle
    private(set) var goal: String = ""
    private(set) var timeline: [TimelineEntry] = []
    private(set) var pendingApproval: ApprovalRequest?
    private(set) var lastSummary: String?
    private(set) var step: Int = 0
    private(set) var messages: [ChatMessage] = []

    private var task: Task<Void, Never>?
    private var abortRequested = false
    private var pendingSteering: [String] = []
    private var lastRequestAt = Date.distantPast
    private var nudges = 0
    private var proseNudged = false
    private var actionsTaken = 0
    private var finishNudges = 0
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private let maxObservationHistory = 6
    /// How many of the newest messages may carry a screenshot. Older ones keep
    /// their text and AX map; the picture is what costs tokens and upload time.
    private let maxImageHistory = 3
    private let maxParallelCalls = 4

    init(dependencies: Dependencies) {
        self.deps = dependencies
    }

    var isRunning: Bool { status == .running }
    var canStart: Bool { status != .running }
    /// True when the user took control and the run is waiting to be resumed.
    private(set) var isPaused = false

    // MARK: Public control surface

    func start(goal rawGoal: String) {
        let goal = rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty else {
            appendTimeline(.error, "Empty goal", AgentLoopError.emptyGoal.localizedDescription)
            return
        }
        guard status != .running else {
            steer(goal)
            return
        }
        self.goal = goal
        messages = []
        timeline = []
        lastSummary = nil
        step = 0
        nudges = 0
        proseNudged = false
        actionsTaken = 0
        finishNudges = 0
        abortRequested = false
        pendingSteering = []
        lastRequestAt = .distantPast
        status = .running
        appendTimeline(.goal, goal)
        task = Task { @MainActor [weak self] in
            await self?.run()
        }
    }

    /// Adds a mid-run instruction. It is delivered with the next observation,
    /// so an in-flight request is never mutated underneath the model.
    func steer(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard status == .running else { return }
        pendingSteering.append(trimmed)
        appendTimeline(.steer, trimmed)
    }

    /// Pauses at the next safe boundary (before a model request or an
    /// action). Used when the user grabs the mouse or types: the run keeps
    /// its state and can continue exactly where it left off.
    func pause() {
        guard status == .running, !isPaused else { return }
        isPaused = true
        appendTimeline(.info, "Paused: you took control")
        SkydeckLog.info("agent paused")
    }

    /// Continues a paused run.
    func resume() {
        guard isPaused else { return }
        isPaused = false
        resumeContinuation?.resume()
        resumeContinuation = nil
        appendTimeline(.info, "Resumed")
        SkydeckLog.info("agent resumed")
    }

    /// Blocks the loop while paused. The continuation is resumed by
    /// `resume()` or by `abort()`/teardown.
    private func waitWhilePaused() async {
        guard isPaused else { return }
        await withCheckedContinuation { continuation in
            if isPaused {
                resumeContinuation = continuation
            } else {
                continuation.resume()
            }
        }
    }

    /// Immediate stop: cancels the in-flight request, denies any pending
    /// approval, and stops the loop at the next boundary.
    func abort() {
        guard status == .running else { return }
        abortRequested = true
        pendingApproval?.resolve(false)
        resumeContinuation?.resume()
        resumeContinuation = nil
        task?.cancel()
        appendTimeline(.info, "Run aborted by the user")
    }

    func resolveApproval(_ approved: Bool) {
        pendingApproval?.resolve(approved)
    }

    /// Dismisses a previous failure banner when a new local command starts.
    func clearFailure() {
        guard !isRunning else { return }
        if case .failed = status {
            status = .idle
        }
    }

    /// Forgets the conversation history and last summary without touching
    /// settings. Ignored while a run is active.
    func resetMemory() {
        guard !isRunning else { return }
        messages = []
        lastSummary = nil
        step = 0
        appendTimeline(.info, "Memory reset")
    }

    private var systemPrompt: String {
        var prompt = ToolCatalog.systemPrompt
        let custom = deps.settings.customInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            prompt += """


            USER CUSTOM INSTRUCTIONS (follow unless they conflict with the safety rules above):
            \(custom)
            """
        }
        return prompt
    }

    // MARK: Main loop

    private func run() async {
        defer { finishRun() }
        do {
            try Task.checkCancellation()
            var observation = try await deps.observe(true)
            guard let firstFrame = observation.frame else { throw AgentLoopError.noScreenshot }

            let opening = PromptBuilder.openingObservationText(
                goal: goal,
                snapshot: observation.snapshot,
                frame: firstFrame
            )
            messages = [
                .system(systemPrompt),
                .observation(opening, jpegData: firstFrame.jpegData)
            ]
            lastRequestAt = Date()

            while !Task.isCancelled && !abortRequested {
                await waitWhilePaused()
                if Task.isCancelled || abortRequested { return }
                if step >= deps.settings.maxSteps {
                    finish(summary: "Reached the \(deps.settings.maxSteps)-step limit. The task may be incomplete; start a new run to continue.")
                    return
                }
                step += 1
                try await pace()

                // Steering that arrived after the last observation still gets
                // delivered before this request, so it is never silently lost.
                if let queued = drainSteering() {
                    messages.append(.user("USER STEERING (highest priority): \(queued)"))
                }

                let context = ExecutionContext(geometry: firstFrame.geometry, snapshot: observation.snapshot)
                let requestStartedAt = Date()
                let response = try await requestCompletion()
                let latency = Int(Date().timeIntervalSince(requestStartedAt) * 1000)
                let toolNames = response.toolCalls.map(\.function.name).joined(separator: ",")
                SkydeckLog.info("agent step=\(step) model latency=\(latency)ms tools=\(toolNames.isEmpty ? "none" : toolNames)")

                if let thought = response.content, !thought.isEmpty {
                    appendTimeline(.thought, thought)
                }
                if abortRequested { return }

                if response.toolCalls.isEmpty {
                    if nudges < 2 {
                        nudges += 1
                        proseNudged = true
                        if let content = response.content, !content.isEmpty {
                            messages.append(.assistant(content))
                        }
                        messages.append(.user("You must continue by calling exactly one tool. Do not reply with prose only."))
                        continue
                    }
                    finish(summary: response.content ?? "The model returned no action.")
                    return
                }
                nudges = 0

                messages.append(.assistant(toolCalls: response.toolCalls, content: response.content))
                let outcome = await executeToolCalls(response.toolCalls, context: context)
                if outcome == .finished || abortRequested { return }

                // No second pace() here: the wait belongs at the top of the
                // loop, once per model request. Resetting the clock after the
                // action made the next step sleep a fresh interval even when
                // the request itself already took longer than that.
                let next = try await deps.observe(false)
                let steering = drainSteering()
                if let frame = next.frame {
                    observation = next
                    let text = PromptBuilder.observationText(
                        step: step,
                        goal: goal,
                        snapshot: next.snapshot,
                        frame: frame,
                        steering: steering
                    )
                    messages.append(.observation(text, jpegData: frame.jpegData))
                } else {
                    let text = PromptBuilder.textOnlyObservation(
                        step: step,
                        goal: goal,
                        snapshot: next.snapshot,
                        steering: steering
                    )
                    messages.append(.user(text))
                }
                trimHistory()
            }
        } catch is CancellationError {
            appendTimeline(.info, "Run cancelled")
        } catch {
            status = .failed(error.localizedDescription)
            appendTimeline(.error, "Run failed", error.localizedDescription)
            SkydeckLog.error("agent failed: \(error.localizedDescription)")
        }
    }

    private func requestCompletion() async throws -> ChatResponse {
        guard let endpoint = deps.settings.chatEndpoint else {
            throw LLMError.invalidBaseURL(deps.settings.baseURL)
        }
        guard let key = deps.apiKeyProvider(), !key.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw LLMError.missingAPIKey
        }
        let body = ChatRequest(
            model: deps.settings.modelID,
            messages: messages,
            tools: ToolCatalog.tools,
            toolChoice: "auto",
            temperature: 0.1,
            maxTokens: 3000
        )
        deps.settings.recordRequestStarted()
        let response = try await deps.makeClient().complete(
            ChatCompletionCall(endpoint: endpoint, apiKey: key, body: body)
        )
        if let usage = response.usage {
            deps.settings.record(usage: usage, rateLimit: response.rateLimit)
            deps.onUsage?(usage, response.rateLimit)
        } else if let rateLimit = response.rateLimit {
            deps.settings.record(rateLimit: rateLimit)
        }
        return response
    }

    // MARK: Tool execution

    private func executeToolCalls(_ calls: [ToolCall], context: ExecutionContext) async -> ToolOutcome {
        var outcome: ToolOutcome = .continueRun
        for (index, call) in calls.enumerated() {
            if index >= maxParallelCalls {
                messages.append(.tool(callId: call.id, name: call.function.name, content: "Skipped: too many tool calls in one turn."))
                continue
            }
            if outcome == .finished {
                messages.append(.tool(callId: call.id, name: call.function.name, content: "Not executed: the run already finished."))
                continue
            }
            if abortRequested || Task.isCancelled {
                messages.append(.tool(callId: call.id, name: call.function.name, content: "Aborted by the user."))
                continue
            }
            // A takeover can arrive between two calls in the same turn.
            await waitWhilePaused()
            if abortRequested || Task.isCancelled {
                messages.append(.tool(callId: call.id, name: call.function.name, content: "Aborted by the user."))
                continue
            }
            // Any attempted tool call (even one later denied or malformed)
            // means the model did not just sit there, so finish is accepted.
            if call.function.name != "finish" {
                actionsTaken += 1
            }
            do {
                let action = try AgentAction.parse(
                    toolName: call.function.name,
                    argumentsJSON: call.function.arguments
                )
                if case .finish(let summary) = action {
                    // A finish that races with new speech is premature: apply
                    // the steering and keep going instead of dropping it.
                    if let steering = drainSteering() {
                        messages.append(.tool(callId: call.id, name: call.function.name, content: "Finish deferred: the user added new instructions."))
                        messages.append(.user("USER STEERING (highest priority): \(steering)\nContinue toward the updated goal, then call finish when it is complete."))
                        appendTimeline(.steer, steering)
                        SkydeckLog.info("agent finish deferred for steering")
                        continue
                    }
                    // Finishing on the very first step without having done
                    // anything usually means "the app was still loading" or a
                    // lazy model. Ask once for a concrete action instead of
                    // hanging the user with an empty run. If the model was
                    // already nudged for replying with prose only, accept it.
                    if actionsTaken == 0 && finishNudges < 1 && !proseNudged {
                        finishNudges += 1
                        messages.append(.tool(callId: call.id, name: call.function.name, content: "Finish deferred: no action has been taken yet."))
                        messages.append(.user("You have not taken any action yet, so the goal is probably not complete. Look at the screen: if the app is still loading, call wait; otherwise take the next concrete action. Call finish only when the goal is genuinely done or blocked."))
                        SkydeckLog.info("agent finish deferred: no actions yet")
                        continue
                    }
                    messages.append(.tool(callId: call.id, name: call.function.name, content: "Completed."))
                    finish(summary: summary)
                    outcome = .finished
                    continue
                }

                let decision = SafetyPolicy.decision(
                    for: action,
                    snapshot: context.snapshot,
                    confirmDestructive: deps.settings.confirmDestructive,
                    requireShellApproval: deps.settings.requireShellApproval
                )
                switch decision {
                case .allow:
                    break
                case .deny(let reason):
                    appendTimeline(.error, "Blocked by safety policy", reason)
                    SkydeckLog.info("agent blocked action=\(action.toolName)")
                    messages.append(.tool(
                        callId: call.id,
                        name: call.function.name,
                        content: "Blocked by Skydeck safety policy: \(reason) Do not retry this command; choose a targeted, safer alternative."
                    ))
                    continue
                case .requiresApproval(let reason):
                    appendTimeline(.approval, "Waiting for approval: \(action.summary)", reason)
                    let request = ApprovalRequest(action: action, reason: reason)
                    pendingApproval = request
                    deps.onApprovalStateChanged?(true)
                    deps.onApprovalRequested?()
                    let approved = await request.wait()
                    pendingApproval = nil
                    deps.onApprovalStateChanged?(false)
                    if abortRequested {
                        messages.append(.tool(callId: call.id, name: call.function.name, content: "Aborted by the user."))
                        continue
                    }
                    guard approved else {
                        appendTimeline(.info, "Denied: \(action.summary)")
                        messages.append(.tool(
                            callId: call.id,
                            name: call.function.name,
                            content: "The user denied this action. Do not retry it; choose a safer alternative or call finish and explain."
                        ))
                        continue
                    }
                }

                appendTimeline(.action, action.summary)
                logAction(action)
                let executeStartedAt = Date()
                let result = try await deps.execute(action, context)
                let elapsed = Int(Date().timeIntervalSince(executeStartedAt) * 1000)
                SkydeckLog.info("agent step=\(step) ran \(action.toolName) \(elapsed)ms resultChars=\(result.count)")
                messages.append(.tool(callId: call.id, name: call.function.name, content: result))
            } catch {
                appendTimeline(.error, error.localizedDescription)
                messages.append(.tool(
                    callId: call.id,
                    name: call.function.name,
                    content: "Error: \(error.localizedDescription)"
                ))
            }
        }
        return outcome
    }

    // MARK: Helpers

    private func finish(summary: String) {
        lastSummary = summary
        appendTimeline(.success, "Finished", summary)
        SkydeckLog.info("agent finished steps=\(step) actions=\(actionsTaken) summary=\(summary.prefix(120))")
        deps.onFinished?(summary)
    }

    private func finishRun() {
        task = nil
        resumeContinuation?.resume()
        resumeContinuation = nil
        isPaused = false
        if pendingApproval != nil {
            pendingApproval?.resolve(false)
            pendingApproval = nil
            deps.onApprovalStateChanged?(false)
        }
        if !pendingSteering.isEmpty {
            SkydeckLog.info("agent run ended with \(pendingSteering.count) undelivered steering item(s)")
        }
        if case .failed = status {
            // Keep the failure visible until the user starts a new run.
        } else {
            status = .idle
        }
        deps.onRunEnded?()
    }

    /// Diagnostic line per executed action. Values that may contain private
    /// text (typed text, shell commands) are reduced to their length.
    private func logAction(_ action: AgentAction) {
        var detail = ""
        switch action {
        case .typeText(let text, _):
            detail = " chars=\(text.count)"
        case .runShell(let command):
            detail = " chars=\(command.count)"
        case .finish(let summary):
            detail = " summary=\(summary.prefix(120))"
        case .openApp(let name):
            detail = " app=\(name)"
        case .openURL(let url):
            detail = " host=\(URL(string: url)?.host ?? "?")"
        case .pressKey(let combo):
            detail = " key=\(combo)"
        case .click(let elementID, let x, let y, _):
            detail = elementID.map { " element=\($0)" } ?? " x=\(x ?? 0) y=\(y ?? 0)"
        default:
            break
        }
        SkydeckLog.info("agent step=\(step) action=\(action.toolName)\(detail)")
    }

    private func pace() async throws {
        let minimumInterval = 1.0 / max(deps.settings.framesPerSecond, 0.5)
        let elapsed = Date().timeIntervalSince(lastRequestAt)
        if elapsed < minimumInterval {
            try await Task.sleep(for: .seconds(minimumInterval - elapsed))
        }
        lastRequestAt = Date()
    }

    private func drainSteering() -> String? {
        guard !pendingSteering.isEmpty else { return nil }
        let joined = pendingSteering.joined(separator: " | ")
        pendingSteering.removeAll()
        return joined
    }

    /// Keeps the opening goal turn and the most recent observations while
    /// never cutting between an assistant tool call and its tool results.
    private func trimHistory() {
        if messages.count > 2 {
            let system = messages[0]
            let opening = messages[1]
            let rest = Array(messages.dropFirst(2))
            let userIndices = rest.enumerated()
                .filter { $0.element.role == .user }
                .map(\.offset)
            if userIndices.count > maxObservationHistory {
                let cut = userIndices[userIndices.count - maxObservationHistory]
                messages = [system, opening] + rest[cut...]
            }
        }
        messages = Self.strippingOldImages(from: messages, keeping: maxImageHistory)
    }

    /// Keeps image parts only in the newest `keeping` messages that carry one.
    /// Text stays, roles and message count never change, so the conversation
    /// remains valid for the provider.
    nonisolated static func strippingOldImages(from messages: [ChatMessage], keeping: Int) -> [ChatMessage] {
        var result = messages
        var remaining = max(keeping, 1)
        for index in result.indices.reversed() {
            guard case .parts(var parts)? = result[index].content,
                  parts.contains(where: \.isImage) else { continue }
            if remaining > 0 {
                remaining -= 1
            } else {
                parts.removeAll(where: \.isImage)
                result[index].content = .parts(parts)
            }
        }
        return result
    }

    private func appendTimeline(_ kind: TimelineEntry.Kind, _ title: String, _ detail: String? = nil) {
        timeline.append(TimelineEntry(kind: kind, title: title, detail: detail))
        if timeline.count > 250 {
            timeline.removeFirst(timeline.count - 250)
        }
    }
}

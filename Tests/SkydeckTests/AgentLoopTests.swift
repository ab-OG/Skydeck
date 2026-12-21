import Foundation
import Testing
@testable import Skydeck

// MARK: - Scripted model

actor MockLLMClient: LLMClient {
    private var script: [Result<ChatResponse, LLMError>]
    private(set) var requests: [ChatRequest] = []

    init(_ script: [Result<ChatResponse, LLMError>]) {
        self.script = script
    }

    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        requests.append(call.body)
        guard !script.isEmpty else {
            throw LLMError.api(message: "Mock script exhausted")
        }
        return try script.removeFirst().get()
    }

    func requestCount() -> Int { requests.count }
    func lastRequest() -> ChatRequest? { requests.last }
}

struct HangingLLMClient: LLMClient {
    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        try await Task.sleep(for: .seconds(30))
        return ChatResponse()
    }
}

/// Returns each scripted response after a fixed delay, so tests can act while
/// a request is in flight.
actor DelayedMockLLMClient: LLMClient {
    private var script: [Result<ChatResponse, LLMError>]
    private let delay: Duration
    private(set) var requests: [ChatRequest] = []

    init(_ script: [Result<ChatResponse, LLMError>], delay: Duration) {
        self.script = script
        self.delay = delay
    }

    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        requests.append(call.body)
        try await Task.sleep(for: delay)
        guard !script.isEmpty else {
            throw LLMError.api(message: "Mock script exhausted")
        }
        return try script.removeFirst().get()
    }

    func requestCount() -> Int { requests.count }
}

// MARK: - Loop tests

@Suite("Agent loop", .serialized)
@MainActor
struct AgentLoopTests {
    private func makeSettings() -> (SettingsStore, UserDefaults, String) {
        let name = "SkydeckTests.Agent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let store = SettingsStore(defaults: defaults)
        store.framesPerSecond = 100 // keep pacing out of the test's way
        return (store, defaults, name)
    }

    private func observation() -> AgentLoop.AgentObservation {
        let frame = ScreenFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: DisplayGeometry(
                displayID: 1,
                cgBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
                pixelWidth: 1024,
                pixelHeight: 640
            ),
            capturedAt: Date(),
            sequence: 1,
            changeScore: 1
        )
        return AgentLoop.AgentObservation(frame: frame, snapshot: nil)
    }

    private func makeLoop(
        settings: SettingsStore,
        client: any LLMClient,
        approvalStates: Box<[Bool]>? = nil,
        execute: @escaping @MainActor (AgentAction, AgentLoop.ExecutionContext) async throws -> String = { _, _ in "ok" }
    ) -> AgentLoop {
        let sample = observation()
        let dependencies = AgentLoop.Dependencies(
            settings: settings,
            apiKeyProvider: { "test-key" },
            makeClient: { client },
            observe: { _ in sample },
            execute: execute,
            onUsage: nil,
            onFinished: nil,
            onRunEnded: nil,
            onApprovalRequested: nil,
            onApprovalStateChanged: { pending in approvalStates?.value.append(pending) }
        )
        return AgentLoop(dependencies: dependencies)
    }

    private func toolResponse(_ name: String, _ arguments: String, content: String? = nil) -> ChatResponse {
        ChatResponse(
            content: content,
            toolCalls: [ToolCall(function: FunctionCall(name: name, arguments: arguments))],
            finishReason: "tool_calls"
        )
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func finishesImmediatelyOnFinishTool() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        // The first finish on step 1 with no action is deferred once, so the
        // script needs a second finish to actually end the run.
        let mock = MockLLMClient([
            .success(toolResponse("finish", #"{"summary":"Not done yet"}"#)),
            .success(toolResponse("finish", #"{"summary":"All done"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Do the thing")
        #expect(await waitUntil { !loop.isRunning })
        #expect(loop.lastSummary == "All done")
        #expect(loop.status == .idle)
        #expect(loop.timeline.contains(where: { $0.kind == .success }))
        let count = await mock.requestCount()
        #expect(count == 2)
    }

    @Test func finishIsDeferredWhenSteeringArrivesMidRequest() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let mock = DelayedMockLLMClient([
            .success(toolResponse("wait", #"{"seconds":0.01}"#)),
            .success(toolResponse("finish", #"{"summary":"Premature"}"#)),
            .success(toolResponse("finish", #"{"summary":"Done with steering"}"#))
        ], delay: .milliseconds(200))
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Start")

        // Wait until the finish request is in flight, then steer: the finish
        // must be deferred and the steering honored.
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, await mock.requestCount() < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        loop.steer("Actually open Safari")

        #expect(await waitUntil(timeout: 5) { !loop.isRunning })
        #expect(loop.lastSummary == "Done with steering")
    }

    @Test func deniedShellCommandNeverExecutes() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let executed = Box<[String]>([])
        let mock = MockLLMClient([
            .success(toolResponse("run_shell", #"{"command":"rm -rf ~/tmp"}"#)),
            .success(toolResponse("finish", #"{"summary":"Finished after denial"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock) { action, _ in
            if case .runShell(let command) = action { executed.value.append(command) }
            return "executed"
        }

        loop.start(goal: "Delete a folder")
        #expect(await waitUntil { loop.pendingApproval != nil })
        #expect(loop.pendingApproval?.detail == "rm -rf ~/tmp")
        loop.resolveApproval(false)
        #expect(await waitUntil { !loop.isRunning })
        #expect(executed.value.isEmpty)
        #expect(loop.lastSummary == "Finished after denial")
    }

    @Test func approvedShellCommandExecutes() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let executed = Box<[String]>([])
        let approvalStates = Box<[Bool]>([])
        let mock = MockLLMClient([
            .success(toolResponse("run_shell", #"{"command":"echo hi"}"#)),
            .success(toolResponse("finish", #"{"summary":"Ran it"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock, approvalStates: approvalStates) { action, _ in
            if case .runShell(let command) = action { executed.value.append(command) }
            return "exit_code: 0"
        }

        loop.start(goal: "Say hi in the terminal")
        #expect(await waitUntil { loop.pendingApproval != nil })
        loop.resolveApproval(true)
        #expect(await waitUntil { !loop.isRunning })
        #expect(executed.value == ["echo hi"])
        // Pending then resolved: the kill switch pauses in between.
        #expect(approvalStates.value == [true, false])
    }

    @Test func abortStopsRunAndDisarms() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let loop = makeLoop(settings: settings, client: HangingLLMClient())
        loop.start(goal: "Hang forever")
        try? await Task.sleep(for: .milliseconds(80))
        #expect(loop.isRunning)
        loop.abort()
        #expect(await waitUntil { !loop.isRunning })
        #expect(loop.status == .idle)
        #expect(loop.timeline.contains(where: { $0.title.lowercased().contains("abort") }))
    }

    @Test func malformedToolCallRecovers() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let mock = MockLLMClient([
            .success(toolResponse("click", "{}")),
            .success(toolResponse("finish", #"{"summary":"Recovered"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Click something")
        #expect(await waitUntil { !loop.isRunning })
        #expect(loop.lastSummary == "Recovered")
        #expect(loop.timeline.contains(where: { $0.kind == .error }))
    }

    @Test func proseOnlyResponseIsNudged() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let mock = MockLLMClient([
            .success(ChatResponse(content: "I am thinking about it")),
            .success(toolResponse("finish", #"{"summary":"Done after nudge"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Think first")
        #expect(await waitUntil { !loop.isRunning })
        #expect(loop.lastSummary == "Done after nudge")
        let count = await mock.requestCount()
        #expect(count == 2)
        let last = await mock.lastRequest()
        #expect(last?.messages.contains(where: { $0.content?.plainText.contains("calling exactly one tool") == true }) == true)
    }

    @Test func stepLimitEndsRun() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }
        settings.maxSteps = 5

        let script = (0..<10).map { _ in
            Result<ChatResponse, LLMError>.success(
                ChatResponse(
                    toolCalls: [ToolCall(function: FunctionCall(name: "wait", arguments: #"{"seconds":0.01}"#))]
                )
            )
        }
        let mock = MockLLMClient(script)
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Loop forever")
        #expect(await waitUntil(timeout: 5) { !loop.isRunning })
        #expect(loop.lastSummary?.contains("step limit") == true)
    }

    @Test func policyDeniedShellNeverExecutes() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }
        settings.requireShellApproval = false

        let executed = Box<[String]>([])
        let mock = MockLLMClient([
            .success(toolResponse("run_shell", #"{"command":"killall -9 Finder"}"#)),
            .success(toolResponse("finish", #"{"summary":"Blocked and stopped"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock) { action, _ in
            if case .runShell(let command) = action { executed.value.append(command) }
            return "executed"
        }

        loop.start(goal: "Close everything")
        #expect(await waitUntil { !loop.isRunning })
        #expect(executed.value.isEmpty)
        #expect(loop.lastSummary == "Blocked and stopped")
        let last = await mock.lastRequest()
        let allText = last?.messages.compactMap { $0.content?.plainText }.joined(separator: "\n") ?? ""
        #expect(allText.contains("Blocked by Skydeck safety policy"))
    }

    @Test func pauseBlocksBeforeActionAndResumeContinues() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let mock = DelayedMockLLMClient([
            .success(toolResponse("wait", #"{"seconds":0.01}"#)),
            .success(toolResponse("finish", #"{"summary":"Finished after resume"}"#))
        ], delay: .milliseconds(120))
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Start")

        // Pause while the first request is in flight.
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, await mock.requestCount() < 1 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        loop.pause()
        #expect(loop.isPaused)

        // The response arrives, but the action must not run and no new
        // request may start while paused.
        try? await Task.sleep(for: .milliseconds(300))
        let pausedRequests = await mock.requestCount()
        #expect(pausedRequests == 1)
        #expect(loop.isRunning)

        loop.resume()
        #expect(!loop.isPaused)
        #expect(await waitUntil(timeout: 5) { !loop.isRunning })
        #expect(loop.lastSummary == "Finished after resume")
    }

    @Test func abortWhilePausedEndsRun() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let loop = makeLoop(settings: settings, client: HangingLLMClient())
        loop.start(goal: "Hang")
        try? await Task.sleep(for: .milliseconds(80))
        loop.pause()
        #expect(loop.isPaused)
        loop.abort()
        #expect(await waitUntil { !loop.isRunning })
        #expect(!loop.isPaused)
    }

    @Test func observationReanchorsTheGoal() {
        let frame = observation().frame!
        let text = PromptBuilder.observationText(
            step: 3,
            goal: "open Notes and write milk",
            snapshot: nil,
            frame: frame,
            steering: nil
        )
        #expect(text.contains("GOAL (unchanged): open Notes and write milk"))

        let textOnly = PromptBuilder.textOnlyObservation(
            step: 4,
            goal: "open Notes",
            snapshot: nil,
            steering: "use Safari"
        )
        #expect(textOnly.contains("GOAL (unchanged): open Notes"))
        #expect(textOnly.contains("USER STEERING"))
        #expect(textOnly.contains("no visible effect"))
    }

    @Test func oldObservationImagesAreStrippedButTextStays() {
        let image = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let messages: [ChatMessage] = [
            .system("system"),
            .observation("first screen", jpegData: image),
            .observation("second screen", jpegData: image),
            .observation("third screen", jpegData: image),
            .observation("fourth screen", jpegData: image)
        ]
        let stripped = AgentLoop.strippingOldImages(from: messages, keeping: 2)

        #expect(stripped.count == messages.count)
        #expect(stripped.map(\.role) == messages.map(\.role))
        #expect(stripped[1].content?.containsImage == false)
        #expect(stripped[2].content?.containsImage == false)
        #expect(stripped[3].content?.containsImage == true)
        #expect(stripped[4].content?.containsImage == true)
        #expect(stripped[1].content?.plainText.contains("first screen") == true)
    }

    @Test func steeringIsDeliveredWithNextObservation() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        let mock = MockLLMClient([
            .success(toolResponse("wait", #"{"seconds":0.01}"#)),
            .success(toolResponse("finish", #"{"summary":"Steered"}"#))
        ])
        let loop = makeLoop(settings: settings, client: mock)
        loop.start(goal: "Start")
        loop.steer("Actually open Safari")
        #expect(await waitUntil { !loop.isRunning })
        let last = await mock.lastRequest()
        let allText = last?.messages.compactMap { $0.content?.plainText }.joined(separator: "\n") ?? ""
        #expect(allText.contains("Actually open Safari"))
    }
}

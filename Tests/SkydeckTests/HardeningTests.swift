import Foundation
import Testing
@testable import Skydeck

@Suite("Hardening", .serialized)
@MainActor
struct HardeningTests {
    private func makeSettings() -> (SettingsStore, UserDefaults, String) {
        let name = "SkydeckTests.Hardening.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let store = SettingsStore(defaults: defaults)
        store.framesPerSecond = 100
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

    private func finishResponse(_ summary: String) -> ChatResponse {
        ChatResponse(
            toolCalls: [ToolCall(function: FunctionCall(name: "finish", arguments: #"{"summary":"\#(summary)"}"#))]
        )
    }

    // MARK: Settings persistence

    @Test func customInstructionsAndCursorSpeedPersist() {
        let (store, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(store.cursorSpeed == 1.0)
        #expect(store.customInstructions.isEmpty)

        store.customInstructions = "Prefer keyboard shortcuts."
        store.cursorSpeed = 1.75

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.customInstructions == "Prefer keyboard shortcuts.")
        #expect(reloaded.cursorSpeed == 1.75)
    }

    @Test func cursorSpeedIsClamped() {
        let name = "SkydeckTests.Hardening.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(99.0, forKey: SettingsKeys.cursorSpeed)
        let store = SettingsStore(defaults: defaults)
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(store.cursorSpeed == 3.0)
    }

    // MARK: Agent memory

    @Test func customInstructionsReachSystemPrompt() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }
        settings.customInstructions = "Always answer in French."

        let mock = MockLLMClient([.success(finishResponse("ok"))])
        let sample = observation()
        let loop = AgentLoop(dependencies: AgentLoop.Dependencies(
            settings: settings,
            apiKeyProvider: { "test-key" },
            makeClient: { mock },
            observe: { _ in sample },
            execute: { _, _ in "ok" },
            onUsage: nil,
            onFinished: nil,
            onRunEnded: nil,
            onApprovalRequested: nil
        ))
        loop.start(goal: "Say hi")
        let deadline = Date().addingTimeInterval(3)
        while loop.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let request = await mock.lastRequest()
        let systemText = request?.messages.first?.content?.plainText ?? ""
        #expect(systemText.contains("Always answer in French."))
        #expect(systemText.contains("USER CUSTOM INSTRUCTIONS"))
    }

    @Test func memoryResetClearsSummaryAndHistory() async {
        let (settings, defaults, name) = makeSettings()
        defer { defaults.removePersistentDomain(forName: name) }

        // The first finish with no action is deferred by the loop, so script
        // a second one that actually completes the run.
        let mock = MockLLMClient([
            .success(finishResponse("not yet")),
            .success(finishResponse("done"))
        ])
        let sample = observation()
        let loop = AgentLoop(dependencies: AgentLoop.Dependencies(
            settings: settings,
            apiKeyProvider: { "test-key" },
            makeClient: { mock },
            observe: { _ in sample },
            execute: { _, _ in "ok" },
            onUsage: nil,
            onFinished: nil,
            onRunEnded: nil,
            onApprovalRequested: nil
        ))
        loop.start(goal: "Do it")
        let deadline = Date().addingTimeInterval(3)
        while loop.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(loop.lastSummary == "done")
        #expect(!loop.messages.isEmpty)

        loop.resetMemory()
        #expect(loop.lastSummary == nil)
        #expect(loop.messages.isEmpty)
    }

    // MARK: Shell cancellation

    @Test func cancellingTheTaskKillsTheShellCommand() async {
        let start = Date()
        let task = Task { await ShellRunner.run(command: "sleep 30", timeout: 8) }
        try? await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = await task.value
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 5, "The shell command should die on cancellation, took \(elapsed)s")
    }

    // MARK: Rate-limit backoff cap

    @Test func longRetryAfterFailsFastInsteadOfSleeping() async {
        let attempts = Box(0)
        MockURLProtocol.handler = { request in
            attempts.value += 1
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: nil,
                headerFields: ["Retry-After": "3600"]
            )!
            return (response, Data(#"{"error":{"message":"daily limit"}}"#.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let client = OpenRouterClient(
            session: URLSession(configuration: configuration),
            retryPolicy: RetryPolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.02, jitterFraction: 0)
        )
        let call = ChatCompletionCall(
            endpoint: URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
            apiKey: "k",
            body: ChatRequest(model: "m", messages: [.user("hi")], tools: [])
        )

        let start = Date()
        do {
            _ = try await client.complete(call)
            Issue.record("Expected a rate-limit error")
        } catch let error as LLMError {
            guard case .rateLimited(let retryAfter, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(retryAfter == 3600)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2, "Must not sleep for the full Retry-After, took \(elapsed)s")
        #expect(attempts.value == 1)
    }
}

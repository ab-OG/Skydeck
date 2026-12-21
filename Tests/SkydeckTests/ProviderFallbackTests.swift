import Foundation
import Testing
@testable import Skydeck

/// Records every call and returns scripted results in order.
actor RecordingLLMClient: LLMClient {
    private var script: [Result<ChatResponse, LLMError>]
    private(set) var calls: [ChatCompletionCall] = []

    init(_ script: [Result<ChatResponse, LLMError>]) {
        self.script = script
    }

    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        calls.append(call)
        guard !script.isEmpty else { throw LLMError.api(message: "Script exhausted") }
        return try script.removeFirst().get()
    }

    func recordedCalls() -> [ChatCompletionCall] { calls }
}

@Suite("Provider fallback")
struct ProviderFallbackTests {
    private func slot(_ name: String, _ host: String, model: String) -> ProviderSlot {
        ProviderSlot(
            name: name,
            endpoint: URL(string: "https://\(host)/v1/chat/completions")!,
            apiKey: "key-\(name)",
            modelID: model
        )
    }

    private func call() -> ChatCompletionCall {
        ChatCompletionCall(
            endpoint: URL(string: "https://primary.example/v1/chat/completions")!,
            apiKey: "primary-key",
            body: ChatRequest(model: "primary-model", messages: [.user("hi")], tools: [])
        )
    }

    @Test func fallsBackWhenTheFirstProviderIsRateLimited() async throws {
        let transport = RecordingLLMClient([
            .failure(.rateLimited(retryAfter: 2, message: "slow down")),
            .success(ChatResponse(model: "gemini-model", content: "hello"))
        ])
        let client = FallbackLLMClient(
            slots: [
                slot("OpenRouter", "openrouter.example", model: "or-model"),
                slot("Gemini", "gemini.example", model: "gemini-model")
            ],
            transport: transport
        )
        let response = try await client.complete(call())
        #expect(response.content == "hello")
        let calls = await transport.recordedCalls()
        #expect(calls.count == 2)
        #expect(calls[1].endpoint.absoluteString == "https://gemini.example/v1/chat/completions")
        #expect(calls[1].body.model == "gemini-model")
        #expect(calls[1].apiKey == "key-Gemini")
        // The goal and the screen context are preserved across the switch.
        #expect(calls[1].body.messages == calls[0].body.messages)
    }

    @Test func badRequestIsNotRetriedElsewhere() async {
        let transport = RecordingLLMClient([
            .failure(.http(status: 400, message: "bad request", retryAfter: nil)),
            .success(ChatResponse(content: "never"))
        ])
        let client = FallbackLLMClient(
            slots: [slot("A", "a.example", model: "a"), slot("B", "b.example", model: "b")],
            transport: transport
        )
        do {
            _ = try await client.complete(call())
            Issue.record("Expected the 400 to be thrown")
        } catch let error as LLMError {
            #expect(error == .http(status: 400, message: "bad request", retryAfter: nil))
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        let calls = await transport.recordedCalls()
        #expect(calls.count == 1)
    }

    @Test func lastGoodProviderIsPreferredNextTime() async throws {
        let rotation = ProviderRotation()
        rotation.markSuccess(1)
        let transport = RecordingLLMClient([.success(ChatResponse(content: "ok"))])
        let client = FallbackLLMClient(
            slots: [slot("A", "a.example", model: "a"), slot("B", "b.example", model: "b")],
            rotation: rotation,
            transport: transport
        )
        _ = try await client.complete(call())
        let calls = await transport.recordedCalls()
        #expect(calls.count == 1)
        #expect(calls[0].endpoint.absoluteString == "https://b.example/v1/chat/completions")
    }

    @Test func failedProviderCoolsDownAndExhaustedOnesAreSkipped() {
        let rotation = ProviderRotation()
        let now = Date()
        rotation.markFailure(0, cooldown: 300)

        #expect(rotation.order(count: 2, now: now.addingTimeInterval(10)) == [1])
        // Nothing ready: the caller must wait instead of hammering.
        #expect(rotation.order(count: 1, now: now.addingTimeInterval(10)) == [])
        // After the cooldown it is eligible again.
        #expect(rotation.order(count: 2, now: now.addingTimeInterval(400)).count == 2)
        #expect(rotation.earliestReady(count: 2, now: now) != nil)
    }

    @Test func cooldownsHonorTheProviderRetryInterval() {
        #expect(FallbackLLMClient.cooldown(for: .rateLimited(retryAfter: 300, message: "")) == 300)
        #expect(FallbackLLMClient.cooldown(for: .rateLimited(retryAfter: nil, message: "")) == 60)
        #expect(FallbackLLMClient.cooldown(for: .insufficientCredits(message: "")) == 3600)
        #expect(FallbackLLMClient.cooldown(for: .http(status: 429, message: "", retryAfter: 120)) == 120)
        #expect(FallbackLLMClient.cooldown(for: .transport("offline")) == 30)
    }

    @Test func exhaustedProvidersAreNotRetried() async {
        let rotation = ProviderRotation()
        rotation.markFailure(0, cooldown: 300)
        rotation.markFailure(1, cooldown: 300)
        let transport = RecordingLLMClient([.success(ChatResponse(content: "never"))])
        let client = FallbackLLMClient(
            slots: [slot("A", "a.example", model: "a"), slot("B", "b.example", model: "b")],
            rotation: rotation,
            transport: transport
        )
        do {
            _ = try await client.complete(call())
            Issue.record("Expected an error")
        } catch let error as LLMError {
            #expect((error.errorDescription ?? "").contains("cooling down"))
        } catch {
            Issue.record("Unexpected error \(error)")
        }
        let calls = await transport.recordedCalls()
        #expect(calls.isEmpty)
    }

    @Test func allProvidersFailingShowsOneClearMessage() async {
        let transport = RecordingLLMClient([
            .failure(.rateLimited(retryAfter: nil, message: "first")),
            .failure(.insufficientCredits(message: "second"))
        ])
        let client = FallbackLLMClient(
            slots: [slot("A", "a.example", model: "a"), slot("B", "b.example", model: "b")],
            transport: transport
        )
        do {
            _ = try await client.complete(call())
            Issue.record("Expected an error")
        } catch let error as LLMError {
            let message = error.errorDescription ?? ""
            #expect(message.contains("All providers are unavailable"))
            #expect(message.contains("A"))
            #expect(message.contains("B"))
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }

    @Test func reportsWhichProviderAnswered() async throws {
        let answered = Box<[String]>([])
        let transport = RecordingLLMClient([.success(ChatResponse(content: "ok"))])
        let client = FallbackLLMClient(
            slots: [slot("Gemini", "gemini.example", model: "g")],
            transport: transport,
            onProviderChange: { name in answered.value.append(name) }
        )
        _ = try await client.complete(call())
        #expect(answered.value == ["Gemini"])
    }

    @Test func providerLabelsAreFriendly() {
        #expect(AppState.providerLabel(for: "https://openrouter.ai/api/v1") == "OpenRouter")
        #expect(AppState.providerLabel(for: "https://generativelanguage.googleapis.com/v1beta/openai") == "Gemini")
        #expect(AppState.providerLabel(for: "https://api.mistral.ai/v1") == "Mistral")
        #expect(AppState.providerLabel(for: "http://localhost:11434/v1") == "Local server")
    }
}

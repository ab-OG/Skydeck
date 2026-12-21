import Foundation
import Testing
@testable import Skydeck

// MARK: - URLSession stub

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

// MARK: - Networking

@Suite("OpenRouter client", .serialized)
struct OpenRouterClientTests {
    private func makeClient(retry: RetryPolicy = RetryPolicy(maxAttempts: 3, baseDelay: 0.01, maxDelay: 0.05, jitterFraction: 0)) -> OpenRouterClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return OpenRouterClient(session: URLSession(configuration: configuration), retryPolicy: retry)
    }

    private var call: ChatCompletionCall {
        ChatCompletionCall(
            endpoint: URL(string: "https://openrouter.ai/api/v1/chat/completions")!,
            apiKey: "sk-or-v1-test",
            body: ChatRequest(model: "nvidia/nemotron-3.5-super-vl:free", messages: [.user("hi")], tools: [])
        )
    }

    private static let successJSON = """
    {"id":"gen-1","model":"nvidia/nemotron-3.5-super-vl:free",
     "choices":[{"message":{"role":"assistant","content":null,
       "tool_calls":[{"id":"call_1","type":"function","function":{"name":"click","arguments":"{\\"element_id\\":\\"e1\\"}"}}]},
       "finish_reason":"tool_calls"}],
     "usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}
    """

    @Test func retriesOn429AndHonorsRetryAfter() async throws {
        let attempts = Box(0)
        MockURLProtocol.handler = { request in
            attempts.value += 1
            if attempts.value == 1 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "0"]
                )!
                return (response, Data(#"{"error":{"code":429,"message":"Rate limit exceeded"}}"#.utf8))
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["X-RateLimit-Limit": "50", "X-RateLimit-Remaining": "49"]
            )!
            return (response, Data(Self.successJSON.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        let response = try await makeClient().complete(call)
        #expect(attempts.value == 2)
        #expect(response.toolCalls.count == 1)
        #expect(response.toolCalls.first?.function.name == "click")
        #expect(response.usage?.totalTokens == 15)
        #expect(response.rateLimit?.limit == 50)
        #expect(response.rateLimit?.remaining == 49)
    }

    @Test func doesNotRetryAuthFailures() async throws {
        let attempts = Box(0)
        MockURLProtocol.handler = { request in
            attempts.value += 1
            let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":{"message":"No auth credentials found"}}"#.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        do {
            _ = try await makeClient().complete(call)
            Issue.record("Expected an authentication error")
        } catch let error as LLMError {
            guard case .http(let status, _, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(status == 401)
        }
        #expect(attempts.value == 1)
    }

    @Test func surfacesInsufficientCredits() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 402, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":{"code":402,"message":"Insufficient credits"}}"#.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        do {
            _ = try await makeClient().complete(call)
            Issue.record("Expected a 402 error")
        } catch let error as LLMError {
            if case .insufficientCredits = error {} else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test func retriesServerErrors() async throws {
        let attempts = Box(0)
        MockURLProtocol.handler = { request in
            attempts.value += 1
            if attempts.value < 3 {
                let response = HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                return (response, Data("overloaded".utf8))
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(Self.successJSON.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        _ = try await makeClient().complete(call)
        #expect(attempts.value == 3)
    }

    @Test func decodesHTTP200ErrorEnvelope() async throws {
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"error":{"message":"Provider fell over"}}"#.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        do {
            _ = try await makeClient().complete(call)
            Issue.record("Expected an API error")
        } catch let error as LLMError {
            if case .api(let message) = error {
                #expect(message.contains("Provider fell over"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test func freeTierUsageFromKeyEndpoint() async throws {
        MockURLProtocol.handler = { request in
            #expect(request.url?.path.hasSuffix("/key") == true)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body = #"{"data":{"free_model_daily_requests":{"used":12,"limit":1000,"remaining":988}}}"#
            return (response, Data(body.utf8))
        }
        defer { MockURLProtocol.handler = nil }

        let usage = try await makeClient().fetchFreeTierUsage(
            apiKey: "sk-or-v1-test",
            keyEndpoint: URL(string: "https://openrouter.ai/api/v1/key")!
        )
        #expect(usage == FreeTierUsage(used: 12, limit: 1000, remaining: 988))
    }

    @Test func parsesAlternateFreeTierShapes() throws {
        let limitsJSON = #"{"data":{"limits":{"free_models_requests":7,"free_models_limit":50}}}"#
        let usage = try OpenRouterClient.parseFreeTierUsage(from: Data(limitsJSON.utf8))
        #expect(usage.used == 7)
        #expect(usage.limit == 50)
        #expect(usage.remaining == 43)

        #expect(throws: LLMError.self) {
            try OpenRouterClient.parseFreeTierUsage(from: Data(#"{"data":{}}"#.utf8))
        }
    }

    @Test func parsesSpendingAndRateLimitSeparately() throws {
        let body = #"{"data":{"free_model_daily_requests":{"used":1,"limit":50,"remaining":49},"usage":0.19,"limit":null,"limit_remaining":null,"rate_limit":{"requests":20,"interval":"60s","note":"deprecated"}}}"#
        let usage = try OpenRouterClient.parseFreeTierUsage(from: Data(body.utf8))
        #expect(usage.used == 1)
        #expect(usage.limit == 50)
        #expect(usage.spendUSD == 0.19)
        #expect(usage.creditLimit == nil)
        #expect(usage.creditRemaining == nil)
        #expect(usage.rateLimitRequests == 20)
        #expect(usage.rateLimitInterval == "60s")
    }

    @Test func parsesRetryAfterSecondsAndHTTPDate() {
        #expect(OpenRouterClient.retryAfter(from: ["retry-after": "12"]) == 12)
        let reset = String(Int(Date().addingTimeInterval(30).timeIntervalSince1970 * 1000))
        let value = OpenRouterClient.retryAfter(from: ["x-ratelimit-reset": reset])
        #expect(value != nil && value! > 20 && value! <= 31)
        #expect(OpenRouterClient.retryAfter(from: [:]) == nil)
    }

    @Test func errorMessageFallsBackToPlainText() {
        #expect(OpenRouterClient.errorMessage(from: Data("bad gateway".utf8)) == "bad gateway")
        #expect(OpenRouterClient.errorMessage(from: Data(#"{"error":{"message":"nope"}}"#.utf8)) == "nope")
    }
}

// MARK: - Settings

@Suite("Settings store", .serialized)
@MainActor
struct SettingsStoreTests {
    private func makeStore() -> (SettingsStore, UserDefaults, String) {
        let name = "SkydeckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (SettingsStore(defaults: defaults), defaults, name)
    }

    @Test func endpointBuilding() {
        let (store, defaults, name) = makeStore()
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(store.chatEndpoint?.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
        #expect(store.keyEndpoint?.absoluteString == "https://openrouter.ai/api/v1/key")

        store.baseURL = "https://api.example.com/v1/"
        #expect(store.chatEndpoint?.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(store.keyEndpoint == nil)

        store.baseURL = "https://api.example.com/v1/chat/completions"
        #expect(store.chatEndpoint?.absoluteString == "https://api.example.com/v1/chat/completions")
    }

    @Test func presetApplication() {
        let (store, defaults, name) = makeStore()
        defer { defaults.removePersistentDomain(forName: name) }

        store.apply(preset: .deepSeekFlash)
        #expect(store.modelID == "deepseek/deepseek-v4.1-flash")
        #expect(store.presetID == "deepseek-flash")

        store.modelID = "custom/model"
        store.apply(preset: .custom)
        #expect(store.modelID == "custom/model")
    }

    @Test func clampsPersistedCaptureValues() {
        let name = "SkydeckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set(99.0, forKey: SettingsKeys.fps)
        defaults.set(0.01, forKey: SettingsKeys.jpegQuality)
        defaults.set(10_000, forKey: SettingsKeys.maxImageWidth)
        let store = SettingsStore(defaults: defaults)
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(store.framesPerSecond == 2.0)
        #expect(store.jpegQuality == 0.2)
        #expect(store.maxImageWidth == 1920)
        #expect(store.captureConfiguration.framesPerSecond == 2.0)
    }

    @Test func dailyCounterRollsOver() {
        let name = "SkydeckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        defaults.set("2000-01-01", forKey: SettingsKeys.dailyRequestDay)
        defaults.set(41, forKey: SettingsKeys.dailyRequestCount)

        let store = SettingsStore(defaults: defaults)
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(store.dailyRequestCount == 0)

        store.recordRequestStarted()
        store.recordRequestStarted()
        #expect(store.dailyRequestCount == 2)

        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.dailyRequestCount == 2)
    }

    @Test func approvalSoundDefaultsOnAndPersists() {
        let (store, defaults, name) = makeStore()
        defer { defaults.removePersistentDomain(forName: name) }

        #expect(store.approvalSound)
        store.approvalSound = false
        let reloaded = SettingsStore(defaults: defaults)
        #expect(!reloaded.approvalSound)
    }

    @Test func fallbackProviderDefaultsAndPersistence() {
        let name = "SkydeckTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SkydeckTests.Credentials.\(UUID().uuidString)")
        let store = SettingsStore(defaults: defaults, credentials: CredentialStore(directory: directory))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }

        #expect(store.fallbacks.map(\.provider) == [.gemini, .mistral])
        #expect(store.fallbacks.allSatisfy { $0.enabled })
        #expect(!store.hasFallbackAPIKey(.gemini))
        #expect(!store.hasAnyProviderKey || store.hasStoredAPIKey)

        store.fallbacks[0].modelID = "custom-vision-model"
        store.setFallbackAPIKey(.gemini, "test-gemini-key")
        #expect(store.hasFallbackAPIKey(.gemini))
        #expect(store.hasAnyFallbackKey)
        // A task can run from a fallback key alone (no primary key)…
        #expect(store.hasAnyProviderKey)
        // …but only while that provider is enabled.
        store.fallbacks[0].enabled = false
        #expect(!store.hasEnabledFallbackKey)
        store.fallbacks[0].enabled = true
        #expect(store.hasEnabledFallbackKey)

        let reloaded = SettingsStore(defaults: defaults, credentials: CredentialStore(directory: directory))
        #expect(reloaded.fallbacks[0].modelID == "custom-vision-model")
        #expect(reloaded.fallbackAPIKey(.gemini) == "test-gemini-key")

        store.setFallbackAPIKey(.gemini, nil)
        #expect(!store.hasFallbackAPIKey(.gemini))
    }

    @Test func freeTierUsagePersists() {
        let (store, defaults, name) = makeStore()
        defer { defaults.removePersistentDomain(forName: name) }

        store.record(freeTier: FreeTierUsage(used: 30, limit: 1000, remaining: 970, spendUSD: 1.25))
        let reloaded = SettingsStore(defaults: defaults)
        #expect(reloaded.lastFreeTierUsage?.limit == 1000)
        #expect(reloaded.lastFreeTierUsage?.used == 30)
        #expect(reloaded.lastFreeTierUsage?.spendUSD == 1.25)
        #expect(reloaded.dailyRequestsRemaining == 970)
    }

    @Test func sessionUsageAccumulates() {
        let (store, defaults, name) = makeStore()
        defer { defaults.removePersistentDomain(forName: name) }

        store.record(usage: TokenUsage(promptTokens: 100, completionTokens: 20), rateLimit: nil)
        store.record(usage: TokenUsage(promptTokens: 50, completionTokens: 10), rateLimit: nil)
        #expect(store.sessionRequests == 2)
        #expect(store.sessionPromptTokens == 150)
        #expect(store.sessionCompletionTokens == 30)
        #expect(store.sessionTokens == 180)
    }

    @Test func rateLimitHeadersUpdateDailyUsage() {
        let (store, defaults, name) = makeStore()
        defer { defaults.removePersistentDomain(forName: name) }

        store.record(
            usage: TokenUsage(promptTokens: 1, completionTokens: 1),
            rateLimit: RateLimitInfo(limit: 50, remaining: 47, resetAt: nil)
        )
        #expect(store.lastFreeTierUsage?.used == 3)
        #expect(store.lastFreeTierUsage?.remaining == 47)
    }
}

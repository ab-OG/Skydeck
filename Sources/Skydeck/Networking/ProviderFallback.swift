import Foundation

/// One provider the agent can talk to: endpoint + key + model together.
struct ProviderSlot: Sendable, Equatable {
    var name: String
    var endpoint: URL
    var apiKey: String
    var modelID: String
}

/// Remembers which provider worked last and cools down ones that just failed,
/// so a dead or exhausted provider is not retried on every single request.
final class ProviderRotation: @unchecked Sendable {
    private let lock = NSLock()
    private var preferred = 0
    private var cooldownUntil: [Int: Date] = [:]

    /// Providers in the order to try: the last good one first, then the rest,
    /// skipping those cooling down. Empty when every provider is cooling
    /// down: the caller should wait instead of hammering them.
    func order(count: Int, now: Date = Date()) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        let ready = (0..<count).filter { (cooldownUntil[$0] ?? .distantPast) <= now }
        guard !ready.isEmpty else { return [] }
        guard let start = ready.firstIndex(of: preferred) else { return ready }
        return Array(ready[start...]) + Array(ready[..<start])
    }

    /// When the first cooling-down provider becomes usable again.
    func earliestReady(count: Int, now: Date = Date()) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return (0..<count)
            .compactMap { cooldownUntil[$0] }
            .filter { $0 > now }
            .min()
    }

    func markSuccess(_ index: Int) {
        lock.lock()
        cooldownUntil[index] = nil
        preferred = index
        lock.unlock()
    }

    func markFailure(_ index: Int, cooldown: TimeInterval = 30) {
        lock.lock()
        cooldownUntil[index] = Date().addingTimeInterval(cooldown)
        lock.unlock()
    }
}

/// Tries each configured provider until one answers. The request itself has
/// no side effects (the model only returns a tool call), so retrying it on the
/// next provider is safe. Tool execution is never replayed.
struct FallbackLLMClient: LLMClient {
    var slots: [ProviderSlot]
    var rotation: ProviderRotation
    var transport: any LLMClient
    /// Called with the answering provider's display name.
    var onProviderChange: (@Sendable (String) -> Void)?

    init(
        slots: [ProviderSlot],
        rotation: ProviderRotation = ProviderRotation(),
        transport: any LLMClient = OpenRouterClient(),
        onProviderChange: (@Sendable (String) -> Void)? = nil
    ) {
        self.slots = slots
        self.rotation = rotation
        self.transport = transport
        self.onProviderChange = onProviderChange
    }

    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        guard !slots.isEmpty else { throw LLMError.missingAPIKey }
        let order = rotation.order(count: slots.count)
        guard !order.isEmpty else {
            let wait = rotation.earliestReady(count: slots.count)
                .map { Int(max($0.timeIntervalSinceNow, 0)) } ?? 0
            throw LLMError.api(message: "All providers are cooling down after failures (next retry in about \(wait)s). Check your keys and usage limits in Settings → Models.")
        }

        var failures: [String] = []
        var lastError: Error?
        for index in order {
            let slot = slots[index]
            var attempt = call
            attempt.endpoint = slot.endpoint
            attempt.apiKey = slot.apiKey
            attempt.body.model = slot.modelID
            do {
                let response = try await transport.complete(attempt)
                rotation.markSuccess(index)
                onProviderChange?(slot.name)
                if index != order.first {
                    SkydeckLog.info("provider fallback: answered by \(slot.name)")
                }
                return response
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as LLMError {
                guard Self.shouldFailOver(error) else { throw error }
                rotation.markFailure(index, cooldown: Self.cooldown(for: error))
                failures.append("\(slot.name): \(Self.shortReason(error))")
                lastError = error
                SkydeckLog.info("provider fallback: \(slot.name) unavailable")
            } catch {
                rotation.markFailure(index)
                failures.append("\(slot.name): \(error.localizedDescription)")
                lastError = error
            }
        }

        if failures.count > 1 {
            throw LLMError.api(message: "All providers are unavailable (\(failures.joined(separator: "; "))). Check your keys and usage limits in Settings → Models.")
        }
        throw lastError ?? LLMError.missingAPIKey
    }

    /// How long to stay away from a provider that just failed. A provider
    /// that says "retry after 300 s" must not be retried after 30.
    static func cooldown(for error: LLMError) -> TimeInterval {
        switch error {
        case .rateLimited(let retryAfter, _):
            return min(max(retryAfter ?? 60, 60), 3600)
        case .insufficientCredits:
            // The user has to add credits or change provider; do not ask again
            // every minute.
            return 3600
        case .http(let status, _, let retryAfter):
            if let retryAfter { return min(max(retryAfter, 60), 3600) }
            return status == 429 || status == 402 ? 300 : 30
        default:
            return 30
        }
    }

    /// Which failures justify trying another provider. A malformed request
    /// (400/422) would fail everywhere, so it is surfaced immediately; auth,
    /// credits, rate limits, missing models and server errors may be specific
    /// to one provider.
    static func shouldFailOver(_ error: LLMError) -> Bool {
        switch error {
        case .rateLimited, .insufficientCredits, .transport, .invalidResponse:
            return true
        case .http(let status, _, _):
            return status == 401 || status == 402 || status == 403 || status == 404
                || status == 408 || status == 429 || (500...599).contains(status)
        case .missingAPIKey, .invalidBaseURL, .api, .decoding:
            return false
        }
    }

    /// Short, safe reason for the combined "all providers" message.
    static func shortReason(_ error: LLMError) -> String {
        switch error {
        case .rateLimited(let retryAfter, _):
            return retryAfter.map { "rate limited (\(Int($0))s)" } ?? "rate limited"
        case .insufficientCredits:
            return "out of credits"
        case .http(let status, _, _):
            return "HTTP \(status)"
        case .transport:
            return "network error"
        case .missingAPIKey:
            return "no API key"
        case .invalidBaseURL:
            return "invalid base URL"
        case .api(let message):
            return String(message.prefix(80))
        case .decoding, .invalidResponse:
            return "bad response"
        }
    }
}

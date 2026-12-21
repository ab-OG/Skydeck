import Foundation

/// Retry policy for transient provider failures. All delays are jittered so
/// several rapid retries never line up into a thundering herd.
struct RetryPolicy: Sendable, Equatable {
    var maxAttempts: Int
    var baseDelay: TimeInterval
    var maxDelay: TimeInterval
    var jitterFraction: Double

    init(
        maxAttempts: Int = 4,
        baseDelay: TimeInterval = 1.0,
        maxDelay: TimeInterval = 20.0,
        jitterFraction: Double = 0.25
    ) {
        self.maxAttempts = maxAttempts
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.jitterFraction = jitterFraction
    }

    /// Exponential backoff: base * 2^(attempt-1), capped, then jittered.
    func delay(attempt: Int) -> TimeInterval {
        let exponent = max(attempt - 1, 0)
        let raw = min(baseDelay * pow(2.0, Double(exponent)), maxDelay)
        let jitter = raw * jitterFraction * Double.random(in: -1...1)
        return max(raw + jitter, 0.1)
    }

    func shouldRetry(status: Int) -> Bool {
        status == 408 || status == 409 || status == 429 || (500...599).contains(status)
    }
}

private struct HTTPResult: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data
}

/// Direct OpenRouter (or any OpenAI-compatible) chat-completions client built
/// on async URLSession. No third-party networking stack.
struct OpenRouterClient: LLMClient {
    let session: URLSession
    let retryPolicy: RetryPolicy

    init(session: URLSession? = nil, retryPolicy: RetryPolicy = RetryPolicy()) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 240
            configuration.httpMaximumConnectionsPerHost = 2
            self.session = URLSession(configuration: configuration)
        }
        self.retryPolicy = retryPolicy
    }

    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        let payload = try JSONEncoder().encode(call.body)
        var attempt = 0
        while true {
            attempt += 1
            let result: HTTPResult
            do {
                result = try await send(call: call, payload: payload)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as LLMError {
                throw error
            } catch {
                if attempt >= retryPolicy.maxAttempts {
                    throw LLMError.transport(error.localizedDescription)
                }
                let delay = retryPolicy.delay(attempt: attempt)
                SkydeckLog.info("provider retry transport wait=\(Int(delay))s attempt=\(attempt)")
                try await Task.sleep(for: .seconds(delay))
                continue
            }

            if (200..<300).contains(result.status) {
                return try decodeSuccess(result, call: call)
            }

            let message = Self.errorMessage(from: result.body)
            let retryAfter = Self.retryAfter(from: result.headers)

            // A provider that asks us to stay away for more than a moment is
            // reported instead of slept on, so the rotation can switch.
            if let retryAfter, retryAfter > 5 {
                throw LLMError.rateLimited(retryAfter: retryAfter, message: message)
            }
            if result.status == 429, attempt < retryPolicy.maxAttempts {
                let delay = retryAfter ?? retryPolicy.delay(attempt: attempt)
                SkydeckLog.info("provider retry status=429 wait=\(Int(delay))s attempt=\(attempt)")
                try await Task.sleep(for: .seconds(delay))
                continue
            }
            if retryPolicy.shouldRetry(status: result.status), attempt < retryPolicy.maxAttempts {
                if let retryAfter, retryAfter > 5 {
                    throw LLMError.http(status: result.status, message: message, retryAfter: retryAfter)
                }
                let delay = retryAfter ?? retryPolicy.delay(attempt: attempt)
                SkydeckLog.info("provider retry status=\(result.status) wait=\(Int(delay))s attempt=\(attempt)")
                try await Task.sleep(for: .seconds(delay))
                continue
            }

            switch result.status {
            case 429:
                throw LLMError.rateLimited(retryAfter: retryAfter, message: message)
            case 402:
                throw LLMError.insufficientCredits(message: message)
            default:
                throw LLMError.http(status: result.status, message: message, retryAfter: retryAfter)
            }
        }
    }

    // MARK: Transport

    private func send(call: ChatCompletionCall, payload: Data) async throws -> HTTPResult {
        var request = URLRequest(url: call.endpoint)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(call.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("https://skydeck.local", forHTTPHeaderField: "HTTP-Referer")
        request.setValue("Skydeck", forHTTPHeaderField: "X-OpenRouter-Title")
        request.setValue("Skydeck/1.0 (macOS)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse("Expected an HTTP response.")
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        return HTTPResult(status: http.statusCode, headers: headers, body: data)
    }

    // MARK: Decoding

    private struct Envelope: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                var content: MessageContent?
                var toolCalls: [ToolCall]?

                enum CodingKeys: String, CodingKey {
                    case content
                    case toolCalls = "tool_calls"
                }
            }

            var message: Message?
            var finishReason: String?

            enum CodingKeys: String, CodingKey {
                case message
                case finishReason = "finish_reason"
            }
        }

        struct Usage: Decodable {
            var promptTokens: Int?
            var completionTokens: Int?
            var totalTokens: Int?

            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
                case totalTokens = "total_tokens"
            }
        }

        struct APIError: Decodable {
            var message: String?
            var code: Int?
        }

        var id: String?
        var model: String?
        var choices: [Choice]?
        var usage: Usage?
        var error: APIError?
    }

    private func decodeSuccess(_ result: HTTPResult, call: ChatCompletionCall) throws -> ChatResponse {
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: result.body)
        } catch {
            let preview = String(data: result.body.prefix(300), encoding: .utf8) ?? "<binary>"
            throw LLMError.decoding("\(error.localizedDescription) Body: \(preview)")
        }
        // Some providers return HTTP 200 with an error object after headers.
        if let apiError = envelope.error, let message = apiError.message {
            throw LLMError.api(message: message)
        }
        let choice = envelope.choices?.first
        let message = choice?.message
        var content = message?.content?.plainText
        if content?.isEmpty == true { content = nil }
        let usage = envelope.usage.map {
            TokenUsage(
                promptTokens: $0.promptTokens ?? 0,
                completionTokens: $0.completionTokens ?? 0,
                totalTokens: $0.totalTokens
            )
        }
        return ChatResponse(
            id: envelope.id,
            model: envelope.model ?? call.body.model,
            content: content,
            toolCalls: message?.toolCalls ?? [],
            finishReason: choice?.finishReason,
            usage: usage,
            rateLimit: Self.rateLimit(from: result.headers)
        )
    }

    // MARK: Header + error parsing

    static func rateLimit(from headers: [String: String]) -> RateLimitInfo? {
        let limit = headers["x-ratelimit-limit"].flatMap(Int.init)
        let remaining = headers["x-ratelimit-remaining"].flatMap(Int.init)
        var resetAt: Date?
        if let raw = headers["x-ratelimit-reset"], let milliseconds = Double(raw) {
            // OpenRouter documents this as milliseconds since the epoch.
            let seconds = milliseconds > 1_000_000_000_000 ? milliseconds / 1000 : milliseconds
            resetAt = Date(timeIntervalSince1970: seconds)
        }
        if limit == nil, remaining == nil, resetAt == nil { return nil }
        return RateLimitInfo(limit: limit, remaining: remaining, resetAt: resetAt)
    }

    static func retryAfter(from headers: [String: String]) -> TimeInterval? {
        if let raw = headers["retry-after"] {
            if let seconds = Double(raw) {
                return max(seconds, 0)
            }
            // HTTP-date form
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: raw) {
                return max(date.timeIntervalSinceNow, 0)
            }
        }
        if let raw = headers["x-ratelimit-reset"], let milliseconds = Double(raw) {
            let seconds = milliseconds > 1_000_000_000_000 ? milliseconds / 1000 : milliseconds
            let reset = Date(timeIntervalSince1970: seconds)
            return max(reset.timeIntervalSinceNow, 0)
        }
        return nil
    }

    static func errorMessage(from body: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let error = object["error"] as? [String: Any],
               let message = error["message"] as? String {
                // OpenRouter puts the upstream provider's reason in
                // error.metadata.raw — that is the difference between a
                // useless "Provider returned error" and an actionable hint.
                var text = message
                let metadata = error["metadata"] as? [String: Any]
                if let provider = metadata?["provider_name"] as? String, !provider.isEmpty {
                    text += " [provider: \(provider)]"
                }
                if let raw = metadata?["raw"] as? String, !raw.isEmpty {
                    text += " — \(raw)"
                }
                return clip(text)
            }
            if let error = object["error"] as? String {
                return clip(error)
            }
            if let message = object["message"] as? String {
                return clip(message)
            }
        }
        let text = String(data: body.prefix(400), encoding: .utf8) ?? ""
        return text.isEmpty ? "No details provided." : clip(text)
    }

    private static func clip(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 400 ? String(trimmed.prefix(400)) + "…" : trimmed
    }

    // MARK: Free-tier usage

    /// Reads the authoritative daily free-model counter from `GET /api/v1/key`.
    func fetchFreeTierUsage(apiKey: String, keyEndpoint: URL) async throws -> FreeTierUsage {
        var request = URLRequest(url: keyEndpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("Skydeck/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse("Expected an HTTP response.")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMError.http(status: http.statusCode, message: Self.errorMessage(from: data), retryAfter: nil)
        }
        return try Self.parseFreeTierUsage(from: data)
    }

    /// Tolerant parser: OpenRouter nests the counter under `data`, and field
    /// names have changed over time, so known shapes are tried in order.
    static func parseFreeTierUsage(from data: Data) throws -> FreeTierUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LLMError.decoding("The /key response was not a JSON object.")
        }
        let payload = (root["data"] as? [String: Any]) ?? root

        func int(in object: [String: Any], keys: [String]) -> Int? {
            for key in keys {
                if let value = object[key] as? Int { return value }
                if let value = object[key] as? Double { return Int(value) }
                if let value = object[key] as? String, let parsed = Int(value) { return parsed }
            }
            return nil
        }

        var usage: FreeTierUsage?
        if let daily = payload["free_model_daily_requests"] as? [String: Any] {
            let used = int(in: daily, keys: ["used", "usage", "count"]) ?? 0
            let limit = int(in: daily, keys: ["limit", "quota", "max"]) ?? ProviderCatalog.defaultFreeDailyAllowance
            let remaining = int(in: daily, keys: ["remaining", "left"])
            usage = FreeTierUsage(used: used, limit: limit, remaining: remaining)
        } else if let limits = payload["limits"] as? [String: Any] {
            let used = int(in: limits, keys: ["free_models_requests", "requests"])
            let limit = int(in: limits, keys: ["free_models_limit", "requests_limit"])
            if let used {
                usage = FreeTierUsage(
                    used: used,
                    limit: limit ?? ProviderCatalog.defaultFreeDailyAllowance,
                    remaining: limit.map { max($0 - used, 0) }
                )
            }
        } else if let rateLimit = payload["rate_limit"] as? [String: Any],
                  let requests = rateLimit["requests"] as? Int, requests > 0 {
            usage = FreeTierUsage(used: 0, limit: requests, remaining: requests)
        }
        guard var result = usage else {
            throw LLMError.decoding("The /key response did not include a recognizable free-tier counter.")
        }

        // Account-level information is separate from the daily free counter:
        // spending, credits and the provider rate limit.
        func number(_ keys: [String]) -> Double? {
            for key in keys {
                if let value = payload[key] as? Double { return value }
                if let value = payload[key] as? Int { return Double(value) }
                if let value = payload[key] as? NSNumber { return value.doubleValue }
            }
            return nil
        }
        result.spendUSD = number(["usage"])
        result.creditLimit = number(["limit"])
        result.creditRemaining = number(["limit_remaining"])
        if let rate = payload["rate_limit"] as? [String: Any] {
            if let requests = rate["requests"] as? Int, requests > 0 {
                result.rateLimitRequests = requests
            }
            result.rateLimitInterval = rate["interval"] as? String
        }
        return result
    }
}

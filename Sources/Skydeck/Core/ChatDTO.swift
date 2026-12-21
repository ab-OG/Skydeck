import Foundation

// MARK: - JSON value

/// A small, `Sendable` JSON tree used for tool parameter schemas and the
/// dynamic pieces of the tool-call protocol.
enum JSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .integer(let value): return value
        case .number(let value): return Int(value)
        case .string(let value): return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .number(let value): return value
        case .integer(let value): return Double(value)
        case .string(let value): return Double(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .string(let value): return Bool(value)
        default: return nil
        }
    }
}

// MARK: - Message content

struct ImageURL: Codable, Sendable, Equatable {
    var url: String
    var detail: String?

    init(url: String, detail: String? = nil) {
        self.url = url
        self.detail = detail
    }
}

struct ContentPart: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case text
        case imageURL = "image_url"
    }

    var type: Kind
    var text: String?
    var imageURL: ImageURL?

    static func text(_ value: String) -> ContentPart {
        ContentPart(type: .text, text: value, imageURL: nil)
    }

    /// Builds an in-memory `data:` URL. Nothing ever touches the disk.
    static func image(jpegData: Data) -> ContentPart {
        ContentPart(
            type: .imageURL,
            text: nil,
            imageURL: ImageURL(url: "data:image/jpeg;base64,\(jpegData.base64EncodedString())")
        )
    }

    var isImage: Bool { type == .imageURL }

    enum CodingKeys: String, CodingKey {
        case type, text, imageURL = "image_url"
    }
}

enum MessageContent: Sendable, Equatable {
    case text(String)
    case parts([ContentPart])

    var plainText: String {
        switch self {
        case .text(let value):
            return value
        case .parts(let parts):
            return parts.compactMap(\.text).joined(separator: "\n")
        }
    }

    var containsImage: Bool {
        guard case .parts(let parts) = self else { return false }
        return parts.contains(where: \.isImage)
    }
}

extension MessageContent: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            self = .text(value)
        } else if let parts = try? container.decode([ContentPart].self) {
            self = .parts(parts)
        } else {
            throw DecodingError.typeMismatch(
                MessageContent.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected a string or an array of content parts"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value):
            try container.encode(value)
        case .parts(let parts):
            try container.encode(parts)
        }
    }
}

// MARK: - Messages

struct FunctionCall: Codable, Sendable, Equatable {
    var name: String
    var arguments: String

    init(name: String, arguments: String) {
        self.name = name
        self.arguments = arguments
    }

    enum CodingKeys: String, CodingKey {
        case name, arguments
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        if let string = try? container.decode(String.self, forKey: .arguments) {
            arguments = string
        } else if let tree = try? container.decode(JSONValue.self, forKey: .arguments) {
            // Some OpenAI-compatible providers return arguments as an object
            // instead of the spec's JSON-encoded string. Normalise it.
            let data = try JSONEncoder().encode(tree)
            arguments = String(decoding: data, as: UTF8.self)
        } else {
            arguments = "{}"
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(arguments, forKey: .arguments)
    }
}

struct ToolCall: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var type: String
    var function: FunctionCall

    init(id: String = UUID().uuidString, type: String = "function", function: FunctionCall) {
        self.id = id
        self.type = type
        self.function = function
    }

    enum CodingKeys: String, CodingKey {
        case id, type, function
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? container.decode(String.self, forKey: .id)) ?? UUID().uuidString
        type = (try? container.decode(String.self, forKey: .type)) ?? "function"
        function = try container.decode(FunctionCall.self, forKey: .function)
        if id.isEmpty { id = UUID().uuidString }
    }
}

struct ChatMessage: Codable, Sendable, Equatable {
    enum Role: String, Codable, Sendable {
        case system, user, assistant, tool
    }

    var role: Role
    var content: MessageContent?
    var toolCalls: [ToolCall]?
    var toolCallId: String?
    var name: String?

    init(
        role: Role,
        content: MessageContent? = nil,
        toolCalls: [ToolCall]? = nil,
        toolCallId: String? = nil,
        name: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.name = name
    }

    static func system(_ text: String) -> ChatMessage {
        ChatMessage(role: .system, content: .text(text))
    }

    static func user(_ text: String) -> ChatMessage {
        ChatMessage(role: .user, content: .text(text))
    }

    static func assistant(_ text: String) -> ChatMessage {
        ChatMessage(role: .assistant, content: .text(text))
    }

    static func assistant(toolCalls: [ToolCall], content: String? = nil) -> ChatMessage {
        ChatMessage(
            role: .assistant,
            content: content.map { .text($0) },
            toolCalls: toolCalls
        )
    }

    static func tool(callId: String, name: String, content: String) -> ChatMessage {
        ChatMessage(
            role: .tool,
            content: .text(content),
            toolCallId: callId,
            name: name
        )
    }

    static func observation(_ text: String, jpegData: Data?) -> ChatMessage {
        guard let jpegData else {
            return ChatMessage(role: .user, content: .text(text))
        }
        return ChatMessage(
            role: .user,
            content: .parts([
                .text(text),
                .image(jpegData: jpegData)
            ])
        )
    }

    enum CodingKeys: String, CodingKey {
        case role, content, toolCalls = "tool_calls", toolCallId = "tool_call_id", name
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        role = try container.decode(Role.self, forKey: .role)
        content = try container.decodeIfPresent(MessageContent.self, forKey: .content)
        toolCalls = try container.decodeIfPresent([ToolCall].self, forKey: .toolCalls)
        toolCallId = try container.decodeIfPresent(String.self, forKey: .toolCallId)
        name = try container.decodeIfPresent(String.self, forKey: .name)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(role, forKey: .role)
        if let content {
            try container.encode(content, forKey: .content)
        } else if toolCalls != nil {
            // OpenAI-compatible endpoints expect an explicit null for an
            // assistant tool-call turn with no accompanying prose.
            try container.encodeNil(forKey: .content)
        }
        try container.encodeIfPresent(toolCalls, forKey: .toolCalls)
        try container.encodeIfPresent(toolCallId, forKey: .toolCallId)
        try container.encodeIfPresent(name, forKey: .name)
    }
}

// MARK: - Tools and requests

struct ToolDefinition: Codable, Sendable, Equatable {
    struct FunctionDefinition: Codable, Sendable, Equatable {
        var name: String
        var description: String
        var parameters: JSONValue
    }

    var type: String = "function"
    var function: FunctionDefinition

    init(name: String, description: String, parameters: JSONValue) {
        self.function = FunctionDefinition(name: name, description: description, parameters: parameters)
    }
}

struct ChatRequest: Codable, Sendable, Equatable {
    var model: String
    var messages: [ChatMessage]
    var tools: [ToolDefinition]
    var toolChoice: String = "auto"
    var temperature: Double? = 0.1
    var maxTokens: Int? = 2048

    enum CodingKeys: String, CodingKey {
        case model, messages, tools
        case toolChoice = "tool_choice"
        case temperature
        case maxTokens = "max_tokens"
    }
}

struct ChatCompletionCall: Sendable {
    var endpoint: URL
    var apiKey: String
    var body: ChatRequest

    init(endpoint: URL, apiKey: String, body: ChatRequest) {
        self.endpoint = endpoint
        self.apiKey = apiKey
        self.body = body
    }
}

struct TokenUsage: Codable, Sendable, Equatable {
    var promptTokens: Int
    var completionTokens: Int
    var totalTokens: Int

    init(promptTokens: Int, completionTokens: Int, totalTokens: Int? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.totalTokens = totalTokens ?? (promptTokens + completionTokens)
    }

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }
}

struct RateLimitInfo: Sendable, Equatable {
    var limit: Int?
    var remaining: Int?
    var resetAt: Date?

    init(limit: Int? = nil, remaining: Int? = nil, resetAt: Date? = nil) {
        self.limit = limit
        self.remaining = remaining
        self.resetAt = resetAt
    }
}

struct ChatResponse: Sendable, Equatable {
    var id: String?
    var model: String?
    var content: String?
    var toolCalls: [ToolCall]
    var finishReason: String?
    var usage: TokenUsage?
    var rateLimit: RateLimitInfo?

    init(
        id: String? = nil,
        model: String? = nil,
        content: String? = nil,
        toolCalls: [ToolCall] = [],
        finishReason: String? = nil,
        usage: TokenUsage? = nil,
        rateLimit: RateLimitInfo? = nil
    ) {
        self.id = id
        self.model = model
        self.content = content
        self.toolCalls = toolCalls
        self.finishReason = finishReason
        self.usage = usage
        self.rateLimit = rateLimit
    }
}

/// Live, authoritative usage from `GET /api/v1/key`: the daily free-model
/// counter, the provider rate limit, and account spending/credits.
struct FreeTierUsage: Sendable, Equatable, Codable {
    var used: Int
    var limit: Int
    var remaining: Int?
    var spendUSD: Double?
    var creditLimit: Double?
    var creditRemaining: Double?
    var rateLimitRequests: Int?
    var rateLimitInterval: String?
}

/// The seam between `AgentLoop` and the network so tests can inject a scripted model.
protocol LLMClient: Sendable {
    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse
}

// MARK: - Errors

enum LLMError: Error, LocalizedError, Sendable, Equatable {
    case missingAPIKey
    case invalidBaseURL(String)
    case invalidResponse(String)
    case http(status: Int, message: String, retryAfter: TimeInterval?)
    case rateLimited(retryAfter: TimeInterval?, message: String)
    case insufficientCredits(message: String)
    case api(message: String)
    case transport(String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "No API key saved. Paste your key in Skydeck once and it is kept for future launches."
        case .invalidBaseURL(let value):
            return "The API base URL is invalid: “\(value)”."
        case .invalidResponse(let message):
            return "The provider returned an unreadable response: \(message)"
        case .http(let status, let message, _):
            switch status {
            case 401, 403:
                return "Authentication failed (HTTP \(status)). Check your API key. \(message)"
            case 402:
                return "Insufficient credits (HTTP 402). \(message)"
            case 404:
                return "Model or endpoint not found (HTTP 404). \(message)"
            case 400, 422:
                return "The provider rejected the request (HTTP \(status)). \(message)"
            default:
                return "The provider returned HTTP \(status). \(message)"
            }
        case .rateLimited(let retryAfter, let message):
            if let retryAfter {
                return "Rate limited. Try again in about \(Int(retryAfter.rounded(.up)))s. \(message)"
            }
            return "Rate limited. \(message)"
        case .insufficientCredits(let message):
            return "Insufficient OpenRouter credits. \(message)"
        case .api(let message):
            return message
        case .transport(let message):
            return "Network error: \(message)"
        case .decoding(let message):
            return "Could not decode the provider's response: \(message)"
        }
    }
}

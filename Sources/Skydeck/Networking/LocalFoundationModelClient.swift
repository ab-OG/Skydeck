import AppKit
import Foundation
import FoundationModels
import ImageIO

/// One step's input for the on-device model, derived from the chat request.
struct LocalPromptPlan: Sendable, Equatable {
    var instructions: String
    var conversation: String
    var imageJPEG: Data?
}

/// Builds a compact prompt for Apple's on-device model. The full computer-use
/// history is far too large for its context window, so this keeps the goal,
/// the latest observation and a short tail of actions.
enum LocalPromptBuilder {
    static func plan(for request: ChatRequest, conversationBudget: Int = 3200) -> LocalPromptPlan {
        let messages = request.messages
        // The latest message carrying an image is the current screen; fall
        // back to the last user message when the screen did not change.
        let latestIndex = messages.lastIndex(where: { $0.content?.containsImage == true })
            ?? messages.lastIndex(where: { $0.role == .user })

        var imageJPEG: Data?
        var latestText = ""
        if let latestIndex {
            imageJPEG = imageData(in: messages[latestIndex].content)
            // Include anything said after the screenshot (steering) as well:
            // the newest screenshot is still the current screen because a
            // changed screen always appends a new image observation.
            latestText = messages[latestIndex...]
                .map { $0.content?.plainText ?? "" }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }

        var history: [String] = []
        let cutoff = latestIndex ?? messages.endIndex
        for message in messages[..<cutoff].suffix(6) {
            let line = historyLine(for: message)
            guard !line.isEmpty else { continue }
            history.append(String(line.prefix(260)))
        }
        let historyText = history.joined(separator: "\n")
        let prefix = historyText.isEmpty ? "" : historyText + "\n\n"
        let header = "CURRENT SCREEN:\n"
        let remaining = max(conversationBudget - prefix.count - header.count, 200)
        let latest = String(latestText.prefix(remaining))

        return LocalPromptPlan(
            instructions: instructionsText(tools: request.tools),
            conversation: prefix + header + latest,
            imageJPEG: imageJPEG
        )
    }

    static func instructionsText(tools: [ToolDefinition]) -> String {
        var lines: [String] = [
            "You control a real macOS desktop for the user.",
            "Choose exactly ONE tool call per turn: call the tool named act.",
            "act takes tool (a tool name) and arguments (a JSON object string).",
            "Prefer element_id from the AX map over x/y coordinates. Element ids look like e12.3 and are only valid in the current map.",
            "If something is still loading, use wait. When the goal is done or impossible, call finish with a short summary.",
            "Do not repeat an action that had no visible effect.",
            "Available tools:"
        ]
        for tool in tools {
            let name = tool.function.name
            var args: [String] = []
            if case .object(let schema) = tool.function.parameters,
               case .object(let properties)? = schema["properties"] {
                args = properties.keys.sorted()
            }
            let argList = args.isEmpty ? "" : "(\(args.joined(separator: ", ")))"
            lines.append("- \(name)\(argList): \(clip(tool.function.description, 100))")
        }
        return lines.joined(separator: "\n")
    }

    static func imageData(in content: MessageContent?) -> Data? {
        guard case .parts(let parts)? = content else { return nil }
        for part in parts where part.isImage {
            guard let url = part.imageURL?.url,
                  let comma = url.firstIndex(of: ",") else { continue }
            let base64 = String(url[url.index(after: comma)...])
            if let data = Data(base64Encoded: base64) { return data }
        }
        return nil
    }

    private static func historyLine(for message: ChatMessage) -> String {
        switch message.role {
        case .assistant:
            let calls = (message.toolCalls ?? []).map {
                "\($0.function.name) \(String($0.function.arguments.prefix(120)))"
            }
            return calls.isEmpty ? "" : "ACTION: " + calls.joined(separator: "; ")
        case .tool:
            return "RESULT: " + (message.content?.plainText ?? "")
        case .user:
            return "EARLIER: " + (message.content?.plainText ?? "")
        case .system:
            return ""
        }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }
}

// MARK: - Tool

/// Collects the tool calls the on-device model makes during one step.
@available(macOS 27.0, *)
final class LocalActionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(tool: String, arguments: String)] = []

    func record(tool: String, arguments: String) {
        lock.lock()
        entries.append((tool, arguments))
        lock.unlock()
    }

    var recorded: [(tool: String, arguments: String)] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

@available(macOS 27.0, *)
@Generable
struct LocalActionArguments {
    @Guide(description: "Tool name, exactly one of the names listed in the instructions.")
    var tool: String
    @Guide(description: "JSON object with that tool's arguments, e.g. {\"element_id\":\"e12.3\"}. Use {} when it takes none.")
    var arguments: String
}

@available(macOS 27.0, *)
struct LocalActionTool: Tool {
    let recorder: LocalActionRecorder

    let name = "act"
    let description = "Perform exactly one action on the Mac."

    @concurrent
    func call(arguments: LocalActionArguments) async throws -> String {
        recorder.record(tool: arguments.tool, arguments: arguments.arguments)
        return "Action accepted."
    }
}

// MARK: - Client

/// Runs the agent on Apple's on-device Foundation Model: free, private and
/// with no API key. Falls back to the configured provider on any failure
/// (unavailable model, context overflow, generation error).
struct LocalFoundationModelClient: LLMClient {
    static let providerName = "On-device (Apple)"

    var fallback: (any LLMClient)?
    /// Called with the answering provider's display name.
    var onProviderChange: (@Sendable (String) -> Void)?

    static var isAvailable: Bool {
        if #available(macOS 27.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        return false
    }

    static var availabilityDescription: String {
        if #available(macOS 27.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available:
                return "available (free, on-device)"
            case .unavailable(let reason):
                return "unavailable (\(reason))"
            @unknown default:
                return "unknown"
            }
        }
        return "needs macOS 27 or later"
    }

    func complete(_ call: ChatCompletionCall) async throws -> ChatResponse {
        if #available(macOS 27.0, *) {
            do {
                let response = try await Self.completeLocally(call)
                onProviderChange?(Self.providerName)
                return response
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                SkydeckLog.info("local model failed (\(error.localizedDescription)); using the configured provider")
            }
        }
        if let fallback {
            return try await fallback.complete(call)
        }
        throw LLMError.api(message: "The on-device model is unavailable and no provider is configured.")
    }

    @available(macOS 27.0, *)
    private static func completeLocally(_ call: ChatCompletionCall) async throws -> ChatResponse {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            throw LLMError.api(message: "The on-device model is unavailable.")
        }
        let budget = model.contextSize >= 8192 ? 5000 : 3000
        let plan = LocalPromptBuilder.plan(for: call.body, conversationBudget: budget)

        let recorder = LocalActionRecorder()
        let session = LanguageModelSession(
            tools: [LocalActionTool(recorder: recorder)],
            instructions: plan.instructions
        )
        let prompt = Prompt {
            plan.conversation
            if let jpeg = plan.imageJPEG,
               let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
               let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                Attachment(cgImage)
            }
        }
        let started = Date()
        let response = try await session.respond(to: prompt)
        let took = Int(Date().timeIntervalSince(started) * 1000)
        let recorded = recorder.recorded
        SkydeckLog.info("local model answered in \(took)ms calls=\(recorded.count)")

        let toolCalls = recorded.map { entry -> ToolCall in
            ToolCall(function: FunctionCall(name: entry.tool, arguments: normalizedArguments(tool: entry.tool, raw: entry.arguments, content: response.content)))
        }
        return ChatResponse(
            model: "apple-on-device",
            content: response.content,
            toolCalls: toolCalls,
            finishReason: toolCalls.isEmpty ? "stop" : "tool_calls"
        )
    }

    private static func normalizedArguments(tool: String, raw: String, content: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if tool == "finish", !trimmed.hasPrefix("{") {
            let summary = trimmed.isEmpty ? content : trimmed
            if let data = try? JSONSerialization.data(withJSONObject: ["summary": summary]),
               let json = String(data: data, encoding: .utf8) {
                return json
            }
        }
        return trimmed.isEmpty ? "{}" : trimmed
    }
}

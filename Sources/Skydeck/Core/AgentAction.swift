import Foundation

/// A single computer-use action decoded from an LLM tool call.
enum AgentAction: Sendable, Equatable {
    enum ClickType: String, Sendable, CaseIterable {
        case single, double, right
    }

    enum ScrollDirection: String, Sendable, CaseIterable {
        case up, down, left, right
    }

    case click(elementID: String?, x: Double?, y: Double?, clickType: ClickType)
    case typeText(text: String, elementID: String?)
    case pressKey(combo: String)
    case scroll(direction: ScrollDirection, amount: Int, x: Double?, y: Double?)
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    case wait(seconds: Double)
    case guideUser(elementID: String?, x: Double?, y: Double?, label: String)
    case runShell(command: String)
    case openApp(name: String)
    case closeApp(name: String)
    case openURL(url: String)
    case searchWeb(query: String)
    case finish(summary: String)

    var toolName: String {
        switch self {
        case .click: return "click"
        case .typeText: return "type_text"
        case .pressKey: return "press_key"
        case .scroll: return "scroll"
        case .drag: return "drag"
        case .wait: return "wait"
        case .guideUser: return "guide_user"
        case .runShell: return "run_shell"
        case .openApp: return "open_app"
        case .closeApp: return "close_app"
        case .openURL: return "open_url"
        case .searchWeb: return "search_web"
        case .finish: return "finish"
        }
    }

    var isFinish: Bool {
        if case .finish = self { return true }
        return false
    }

    /// Short, human-readable label for the Activity timeline.
    var summary: String {
        switch self {
        case .click(let id, _, _, let type):
            let suffix: String
            switch type {
            case .single: suffix = ""
            case .double: suffix = " (double)"
            case .right: suffix = " (right)"
            }
            if let id {
                return "Click element \(id)\(suffix)"
            }
            return "Click coordinates\(suffix)"
        case .typeText(let text, let id):
            let preview = text.count > 44 ? String(text.prefix(44)) + "…" : text
            if let id { return "Type “\(preview)” into \(id)" }
            return "Type “\(preview)”"
        case .pressKey(let combo):
            return "Press \(combo.uppercased())"
        case .scroll(let direction, let amount, _, _):
            return "Scroll \(direction.rawValue) \(amount)px"
        case .drag:
            return "Drag across the screen"
        case .wait(let seconds):
            return "Wait \(String(format: "%.1f", seconds))s"
        case .guideUser(_, _, _, let label):
            return "Guide: \(label)"
        case .runShell(let command):
            let firstLine = command.split(whereSeparator: \.isNewline).first.map(String.init) ?? command
            let preview = firstLine.count > 46 ? String(firstLine.prefix(46)) + "…" : firstLine
            return "Shell: \(preview)"
        case .openApp(let name):
            return "Open app: \(name)"
        case .closeApp(let name):
            return "Close app: \(name)"
        case .openURL(let url):
            let preview = url.count > 50 ? String(url.prefix(50)) + "…" : url
            return "Open URL: \(preview)"
        case .searchWeb(let query):
            let preview = query.count > 44 ? String(query.prefix(44)) + "…" : query
            return "Search the web: \(preview)"
        case .finish(let summary):
            let preview = summary.count > 60 ? String(summary.prefix(60)) + "…" : summary
            return "Finish: \(preview)"
        }
    }
}

enum AgentActionError: Error, LocalizedError, Equatable, Sendable {
    case invalidArguments(tool: String, reason: String)
    case unknownTool(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments(let tool, let reason):
            return "Invalid arguments for tool “\(tool)”: \(reason)"
        case .unknownTool(let name):
            return "Unknown tool “\(name)”. Use only the tools provided."
        }
    }
}

extension AgentAction {
    /// Decodes a tool call's JSON arguments. Numbers may arrive as strings
    /// from some providers, so numeric coercion is deliberately forgiving.
    static func parse(toolName: String, argumentsJSON: String) throws -> AgentAction {
        let object = try decodeArguments(argumentsJSON, tool: toolName)

        switch toolName {
        case "click":
            let elementID = nonEmptyString(object["element_id"])
            let x = doubleValue(object["x"])
            let y = doubleValue(object["y"])
            guard elementID != nil || (x != nil && y != nil) else {
                throw AgentActionError.invalidArguments(
                    tool: toolName,
                    reason: "provide either element_id or both x and y"
                )
            }
            if elementID == nil, (x == nil || y == nil) {
                throw AgentActionError.invalidArguments(
                    tool: toolName,
                    reason: "x and y must both be numbers"
                )
            }
            let rawType = (object["click_type"] as? String)?.lowercased() ?? "single"
            let clickType = ClickType(rawValue: rawType) ?? .single
            return .click(elementID: elementID, x: x, y: y, clickType: clickType)

        case "type_text":
            guard let text = object["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“text” is required and cannot be empty")
            }
            return .typeText(text: text, elementID: nonEmptyString(object["element_id"]))

        case "press_key":
            guard let combo = nonEmptyString(object["combo"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“combo” is required, e.g. \"cmd+a\" or \"return\"")
            }
            return .pressKey(combo: combo)

        case "scroll":
            guard let rawDirection = (object["direction"] as? String)?.lowercased(),
                  let direction = ScrollDirection(rawValue: rawDirection) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“direction” must be up, down, left, or right")
            }
            let rawAmount = intValue(object["amount"]) ?? 480
            let amount = min(max(rawAmount, 1), 5000)
            let x = doubleValue(object["x"])
            let y = doubleValue(object["y"])
            if (x == nil) != (y == nil) {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "provide both x and y, or neither")
            }
            return .scroll(direction: direction, amount: amount, x: x, y: y)

        case "drag":
            guard let fromX = doubleValue(object["from_x"]),
                  let fromY = doubleValue(object["from_y"]),
                  let toX = doubleValue(object["to_x"]),
                  let toY = doubleValue(object["to_y"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "from_x, from_y, to_x and to_y are required numbers")
            }
            return .drag(fromX: fromX, fromY: fromY, toX: toX, toY: toY)

        case "wait":
            guard let seconds = doubleValue(object["seconds"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“seconds” is required")
            }
            return .wait(seconds: min(max(seconds, 0.05), 10.0))

        case "guide_user":
            guard let label = nonEmptyString(object["label"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“label” is required")
            }
            let elementID = nonEmptyString(object["element_id"])
            let x = doubleValue(object["x"])
            let y = doubleValue(object["y"])
            if elementID == nil, (x == nil || y == nil) {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "provide element_id or both x and y to anchor the guide")
            }
            return .guideUser(elementID: elementID, x: x, y: y, label: label)

        case "run_shell":
            guard let command = nonEmptyString(object["command"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“command” is required")
            }
            return .runShell(command: command)

        case "open_app":
            guard let name = nonEmptyString(object["name"]) ?? nonEmptyString(object["app"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“name” is required, e.g. \"WhatsApp\" or \"Google Chrome\"")
            }
            return .openApp(name: name)

        case "close_app":
            guard let name = nonEmptyString(object["name"]) ?? nonEmptyString(object["app"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“name” is required, e.g. \"Notes\" or \"App Store\"")
            }
            return .closeApp(name: name)

        case "open_url":
            guard let url = nonEmptyString(object["url"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“url” is required, e.g. \"https://example.com\"")
            }
            return .openURL(url: url)

        case "search_web":
            guard let query = nonEmptyString(object["query"]) else {
                throw AgentActionError.invalidArguments(tool: toolName, reason: "“query” is required")
            }
            return .searchWeb(query: query)

        case "finish":
            let summary = nonEmptyString(object["summary"]) ?? "Task complete."
            return .finish(summary: summary)

        default:
            throw AgentActionError.unknownTool(toolName)
        }
    }

    private static func decodeArguments(_ json: String, tool: String) throws -> [String: Any] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8) else {
            throw AgentActionError.invalidArguments(tool: tool, reason: "arguments are not valid UTF-8")
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw AgentActionError.invalidArguments(tool: tool, reason: "arguments are not valid JSON")
        }
        guard let object = parsed as? [String: Any] else {
            throw AgentActionError.invalidArguments(tool: tool, reason: "arguments must be a JSON object")
        }
        return object
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, !(value is Bool) {
            return number.doubleValue.isFinite ? number.doubleValue : nil
        }
        if let string = value as? String {
            let parsed = Double(string.trimmingCharacters(in: .whitespaces))
            return parsed?.isFinite == true ? parsed : nil
        }
        return nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, !(value is Bool) {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }
}

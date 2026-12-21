import CoreGraphics
import Foundation
import Testing
@testable import Skydeck

@Suite("Core model")
struct CoreModelTests {
    // MARK: Action parsing

    @Test func clickWithElementID() throws {
        let action = try AgentAction.parse(toolName: "click", argumentsJSON: #"{"element_id":"e12"}"#)
        #expect(action == .click(elementID: "e12", x: nil, y: nil, clickType: .single))
    }

    @Test func clickWithStringCoordinates() throws {
        let action = try AgentAction.parse(toolName: "click", argumentsJSON: #"{"x":"120.5","y":80,"click_type":"double"}"#)
        #expect(action == .click(elementID: nil, x: 120.5, y: 80, clickType: .double))
    }

    @Test func clickRequiresElementOrBothCoordinates() throws {
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "click", argumentsJSON: #"{"x": 10}"#)
        }
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "click", argumentsJSON: "{}")
        }
    }

    @Test func typeTextRequiresNonEmptyText() throws {
        let action = try AgentAction.parse(toolName: "type_text", argumentsJSON: #"{"text":"hello","element_id":"e3"}"#)
        #expect(action == .typeText(text: "hello", elementID: "e3"))
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "type_text", argumentsJSON: #"{"text":"  "}"#)
        }
    }

    @Test func scrollClampsAmount() throws {
        let action = try AgentAction.parse(toolName: "scroll", argumentsJSON: #"{"direction":"down","amount":99999}"#)
        #expect(action == .scroll(direction: .down, amount: 5000, x: nil, y: nil))
    }

    @Test func scrollRejectsPartialPoint() throws {
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "scroll", argumentsJSON: #"{"direction":"up","amount":100,"x":5}"#)
        }
    }

    @Test func waitClampsSeconds() throws {
        let action = try AgentAction.parse(toolName: "wait", argumentsJSON: #"{"seconds":60}"#)
        #expect(action == .wait(seconds: 10.0))
    }

    @Test func finishAndUnknownTool() throws {
        let action = try AgentAction.parse(toolName: "finish", argumentsJSON: #"{"summary":"All set"}"#)
        #expect(action == .finish(summary: "All set"))
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "teleport", argumentsJSON: "{}")
        }
    }

    @Test func malformedJSONIsRejected() throws {
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "click", argumentsJSON: "{nope")
        }
    }

    // MARK: Display geometry

    @Test func imagePointMapsToGlobalPoint() {
        let geometry = DisplayGeometry(
            displayID: 1,
            cgBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            pixelWidth: 1024,
            pixelHeight: 640
        )
        let global = geometry.globalPoint(forImagePoint: CGPoint(x: 512, y: 320))
        #expect(abs(global.x - 720) < 0.001)
        #expect(abs(global.y - 450) < 0.001)

        let back = geometry.imagePoint(forGlobalPoint: global)
        #expect(abs(back.x - 512) < 0.001)
        #expect(abs(back.y - 320) < 0.001)
    }

    @Test func imagePointRespectsDisplayOrigin() {
        let geometry = DisplayGeometry(
            displayID: 2,
            cgBounds: CGRect(x: 1440, y: -200, width: 1920, height: 1080),
            pixelWidth: 960,
            pixelHeight: 540
        )
        let global = geometry.globalPoint(forImageX: 0, y: 0)
        #expect(global == CGPoint(x: 1440, y: -200))
    }

    @Test func imagePointIsClamped() {
        let geometry = DisplayGeometry(
            displayID: 1,
            cgBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
            pixelWidth: 10,
            pixelHeight: 10
        )
        let global = geometry.globalPoint(forImageX: -50, y: 500)
        #expect(global.x == 0)
        #expect(global.y == 90) // clamped to the last pixel row (height 10 -> index 9)
    }

    // MARK: Key combos

    @Test func keyComboParsing() {
        let cmdA = KeyCombo.parse("cmd+a")
        #expect(cmdA?.keyCode == 0)
        #expect(cmdA?.flags.contains(.maskCommand) == true)

        #expect(KeyCombo.parse("return")?.keyCode == 36)
        #expect(KeyCombo.parse("escape")?.keyCode == 53)

        let controlShiftSpace = KeyCombo.parse("ctrl+shift+space")
        #expect(controlShiftSpace?.keyCode == 49)
        #expect(controlShiftSpace?.flags.contains(.maskControl) == true)
        #expect(controlShiftSpace?.flags.contains(.maskShift) == true)

        #expect(KeyCombo.parse("hyper+z") == nil)
        #expect(KeyCombo.parse("") == nil)
    }

    // MARK: DTO encoding

    @Test func visionContentEncodesDataURL() throws {
        let message = ChatMessage.observation("Look here", jpegData: Data([0x01, 0x02, 0x03]))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(message)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("data:image/jpeg;base64,AQID"))
        #expect(json.contains("\"type\":\"image_url\""))
        #expect(json.contains("\"type\":\"text\""))
    }

    @Test func assistantToolCallRoundTripsWithNullContent() throws {
        let call = ToolCall(function: FunctionCall(name: "click", arguments: #"{"element_id":"e1"}"#))
        let message = ChatMessage.assistant(toolCalls: [call])
        let data = try JSONEncoder().encode(message)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"content\":null"))
        #expect(json.contains("\"tool_calls\""))

        let decoded = try JSONDecoder().decode(ChatMessage.self, from: data)
        #expect(decoded.role == .assistant)
        #expect(decoded.toolCalls?.first?.function.name == "click")
    }

    @Test func toolArgumentsReturnedAsObjectAreNormalised() throws {
        let json = #"{"id":"call_1","type":"function","function":{"name":"click","arguments":{"element_id":"e2"}}}"#
        let call = try JSONDecoder().decode(ToolCall.self, from: Data(json.utf8))
        #expect(call.function.arguments.contains("\"element_id\":\"e2\""))
        let action = try AgentAction.parse(toolName: call.function.name, argumentsJSON: call.function.arguments)
        #expect(action == .click(elementID: "e2", x: nil, y: nil, clickType: .single))
    }

    @Test func toolResultMessageEncodesCallID() throws {
        let message = ChatMessage.tool(callId: "call_9", name: "click", content: "Clicked e1.")
        let data = try JSONEncoder().encode(message)
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"tool_call_id\":\"call_9\""))
        #expect(json.contains("\"role\":\"tool\""))
    }

    @Test func toolCatalogHasUniqueNamesAndValidSchemas() throws {
        let names = ToolCatalog.tools.map(\.function.name)
        #expect(Set(names).count == names.count)
        for tool in ToolCatalog.tools {
            guard case .object(let schema) = tool.function.parameters else {
                Issue.record("\(tool.function.name) parameters must be an object schema")
                continue
            }
            #expect(schema["type"]?.stringValue == "object")
            #expect(schema["properties"] != nil)
        }
    }
}

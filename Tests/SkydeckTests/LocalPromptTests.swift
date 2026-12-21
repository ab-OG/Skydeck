import Foundation
import Testing
@testable import Skydeck

@Suite("Local model prompt")
struct LocalPromptTests {
    @Test func keepsGoalHistoryAndLatestImage() {
        let image = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let request = ChatRequest(
            model: "local",
            messages: [
                .system("system prompt that must not be copied"),
                .observation("GOAL (unchanged): open Notes", jpegData: image),
                .assistant(toolCalls: [ToolCall(function: FunctionCall(name: "click", arguments: #"{"element_id":"e1.1"}"#))]),
                .tool(callId: "1", name: "click", content: "Clicked e1.1"),
                .observation("GOAL (unchanged): open Notes\nAX MAP: e2.2", jpegData: image)
            ],
            tools: ToolCatalog.tools
        )
        let plan = LocalPromptBuilder.plan(for: request)

        #expect(plan.conversation.contains("open Notes"))
        #expect(plan.conversation.contains("Clicked e1.1"))
        #expect(plan.imageJPEG == image)
        #expect(plan.instructions.contains("act"))
        #expect(plan.instructions.contains("click("))
        #expect(!plan.conversation.contains("system prompt that must not be copied"))
    }

    @Test func respectsTheConversationBudget() {
        let long = String(repeating: "a", count: 10_000)
        let request = ChatRequest(model: "local", messages: [.observation(long, jpegData: nil)], tools: [])
        let plan = LocalPromptBuilder.plan(for: request, conversationBudget: 500)
        #expect(plan.conversation.count <= 500 + 1)
        #expect(plan.imageJPEG == nil)
    }

    @Test func reusesTheLatestScreenshotAndKeepsLaterSpeech() {
        let image = Data([0xFF, 0xD8])
        let request = ChatRequest(
            model: "local",
            messages: [
                .observation("old screen", jpegData: image),
                .user("no, click the other one")
            ],
            tools: []
        )
        let plan = LocalPromptBuilder.plan(for: request)
        // The newest screenshot is still the current screen, and the steering
        // that came after it must not be dropped.
        #expect(plan.imageJPEG == image)
        #expect(plan.conversation.contains("no, click the other one"))
    }
}

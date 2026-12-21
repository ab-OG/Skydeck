import Foundation
import Testing
@testable import Skydeck

@Suite("Voice endpointing and approvals")
struct VoiceInputTests {
    @Test func endpointWaitsLongerOnTrailingCommaOrConjunction() {
        #expect(VoiceController.endpointDelay(for: "open WhatsApp") == 700)
        #expect(VoiceController.endpointDelay(for: "Open WhatsApp,") == 1400)
        #expect(VoiceController.endpointDelay(for: "open WhatsApp and") == 1400)
        #expect(VoiceController.endpointDelay(for: "send it to Alex") == 700)
        #expect(VoiceController.endpointDelay(for: "") == 700)
    }

    @Test func approvalWordsMapToDecisions() {
        #expect(AppState.approvalDecision(for: "yes") == true)
        #expect(AppState.approvalDecision(for: "Go ahead.") == true)
        #expect(AppState.approvalDecision(for: "send it") == true)
        #expect(AppState.approvalDecision(for: "no") == false)
        #expect(AppState.approvalDecision(for: "Cancel!") == false)
        #expect(AppState.approvalDecision(for: "maybe later") == nil)
        #expect(AppState.approvalDecision(for: "text Alex") == nil)
    }

    @Test func resumePhrases() {
        #expect(AppState.isResumePhrase("continue"))
        #expect(AppState.isResumePhrase("Resume!"))
        #expect(AppState.isResumePhrase("keep going"))
        #expect(!AppState.isResumePhrase("open Safari"))
        #expect(!AppState.isResumePhrase(""))
    }

    @Test func correctionsDuringRuns() {
        #expect(AppState.looksLikeCorrection("no, use the other one"))
        #expect(AppState.looksLikeCorrection("actually click Send"))
        #expect(AppState.looksLikeCorrection("wait"))
        #expect(AppState.looksLikeCorrection("click the second one instead"))
        #expect(!AppState.looksLikeCorrection("nice weather today"))
        #expect(!AppState.looksLikeCorrection("I'll call you later"))
    }

    @Test func wakeWordOnlyMode() {
        // Strict mode: nothing runs without "Skydeck".
        #expect(AppState.dispatchForBackgroundUtterance("open Safari", requireWakeWord: true, isPaused: false, isRunning: false) == .ignore)
        #expect(AppState.dispatchForBackgroundUtterance("Skydeck, open Safari", requireWakeWord: true, isPaused: false, isRunning: false) == .submit("open Safari"))
        #expect(AppState.dispatchForBackgroundUtterance("Skydeck", requireWakeWord: true, isPaused: false, isRunning: false) == .openBar)

        // Session continuations still work without it.
        #expect(AppState.dispatchForBackgroundUtterance("stop", requireWakeWord: true, isPaused: false, isRunning: true) == .submit("stop"))
        #expect(AppState.dispatchForBackgroundUtterance("resume", requireWakeWord: true, isPaused: true, isRunning: true) == .submit("resume"))
        #expect(AppState.dispatchForBackgroundUtterance("no, the other button", requireWakeWord: true, isPaused: false, isRunning: true) == .submit("no, the other button"))

        // Heuristic mode (setting off) keeps the earlier behavior.
        #expect(AppState.dispatchForBackgroundUtterance("open Safari", requireWakeWord: false, isPaused: false, isRunning: false) == .submit("open Safari"))
        #expect(AppState.dispatchForBackgroundUtterance("what time is it", requireWakeWord: false, isPaused: false, isRunning: false) == .ignore)
    }
}

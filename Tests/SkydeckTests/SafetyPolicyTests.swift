import Foundation
import Testing
@testable import Skydeck

@Suite("Safety policy")
struct SafetyPolicyTests {
    private func snapshot(elements: [AXElementInfo], appName: String = "Notes", bundle: String = "com.apple.Notes") -> AXSnapshot {
        AXSnapshot(
            id: UUID(),
            appName: appName,
            bundleID: bundle,
            pid: 42,
            windowTitle: "Window",
            windowFrame: AXRect(CGRect(x: 0, y: 0, width: 800, height: 600)),
            focusedElementID: elements.first?.id,
            focusedRole: elements.first?.role,
            elements: elements,
            capturedAt: Date()
        )
    }

    private func element(
        id: String = "e1",
        role: String = "Button",
        title: String? = nil,
        label: String? = nil,
        subrole: String? = nil,
        placeholder: String? = nil,
        frame: CGRect = CGRect(x: 10, y: 10, width: 80, height: 24)
    ) -> AXElementInfo {
        AXElementInfo(
            id: id,
            role: role,
            subrole: subrole,
            title: title,
            label: label,
            value: nil,
            placeholder: placeholder,
            enabled: true,
            focused: false,
            frame: AXRect(frame),
            actions: ["AXPress"]
        )
    }

    @Test func destructiveButtonNeedsApproval() {
        let send = element(title: "Send Message")
        let decision = SafetyPolicy.decision(
            for: .click(elementID: "e1", x: nil, y: nil, clickType: .single),
            snapshot: snapshot(elements: [send]),
            confirmDestructive: true,
            requireShellApproval: true
        )
        guard case .requiresApproval(let reason) = decision else {
            Issue.record("Expected approval for a Send button")
            return
        }
        #expect(reason.contains("Send Message"))
    }

    @Test func innocuousButtonIsAllowed() {
        let save = element(title: "Next")
        let decision = SafetyPolicy.decision(
            for: .click(elementID: "e1", x: nil, y: nil, clickType: .single),
            snapshot: snapshot(elements: [save]),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(decision == .allow)
    }

    @Test func coordinateClickIsAllowed() {
        let decision = SafetyPolicy.decision(
            for: .click(elementID: nil, x: 10, y: 20, clickType: .single),
            snapshot: nil,
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(decision == .allow)
    }

    @Test func shellNeedsApprovalUnlessDisabled() {
        let action = AgentAction.runShell(command: "rm -rf ~/tmp")
        #expect(SafetyPolicy.decision(for: action, snapshot: nil, confirmDestructive: true, requireShellApproval: true) != .allow)
        #expect(SafetyPolicy.decision(for: action, snapshot: nil, confirmDestructive: true, requireShellApproval: false) == .allow)
    }

    @Test func bulkTerminationIsDeniedEvenWithoutShellApproval() {
        let commands = [
            "killall -9 Safari Notes",
            "pkill -f Finder",
            "osascript -e 'repeat with a in every application process' -e 'quit a' -e 'end repeat'",
            "sudo shutdown -h now"
        ]
        for command in commands {
            let decision = SafetyPolicy.decision(
                for: .runShell(command: command),
                snapshot: nil,
                confirmDestructive: true,
                requireShellApproval: false
            )
            guard case .deny = decision else {
                Issue.record("Expected deny for “\(command)”, got \(decision)")
                continue
            }
        }
    }

    @Test func targetedShellIsNotTreatedAsBulkTermination() {
        #expect(!SafetyPolicy.isMassTermination("rm -rf build"))
        #expect(!SafetyPolicy.isMassTermination("open -a Notes"))
        #expect(!SafetyPolicy.isMassTermination("git status"))
        #expect(!SafetyPolicy.isMassTermination("echo shutdown"))
    }

    @Test func secureFieldTypingNeedsApproval() {
        let secure = element(role: "TextField", subrole: "SecureTextField", placeholder: "Password")
        let decision = SafetyPolicy.decision(
            for: .typeText(text: "hunter2", elementID: "e1"),
            snapshot: snapshot(elements: [secure]),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(decision != .allow)
    }

    @Test func secretShapedTextNeedsApproval() {
        let field = element(role: "TextField", placeholder: "Notes")
        let decision = SafetyPolicy.decision(
            for: .typeText(text: "sk-or-v1-abcdefghijklmnop1234", elementID: "e1"),
            snapshot: snapshot(elements: [field]),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(decision != .allow)
    }

    @Test func returnInMailNeedsApproval() {
        let decision = SafetyPolicy.decision(
            for: .pressKey(combo: "return"),
            snapshot: snapshot(elements: [], appName: "Mail", bundle: "com.apple.mail"),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(decision != .allow)
    }

    @Test func returnInNotesIsAllowed() {
        let decision = SafetyPolicy.decision(
            for: .pressKey(combo: "return"),
            snapshot: snapshot(elements: [], appName: "Notes", bundle: "com.apple.Notes"),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(decision == .allow)
    }

    @Test func deletingInFinderNeedsApprovalButTextEditingDoesNot() {
        let finder = SafetyPolicy.decision(
            for: .pressKey(combo: "cmd+delete"),
            snapshot: snapshot(elements: [], appName: "Finder", bundle: "com.apple.finder"),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(finder != .allow)

        let editor = SafetyPolicy.decision(
            for: .pressKey(combo: "cmd+delete"),
            snapshot: snapshot(elements: [], appName: "Notes", bundle: "com.apple.Notes"),
            confirmDestructive: true,
            requireShellApproval: true
        )
        #expect(editor == .allow)
    }

    @Test func destructiveMatchingIsSubstringBased() {
        #expect(SafetyPolicy.matchesDestructive("Delete"))
        #expect(SafetyPolicy.matchesDestructive("SEND EMAIL"))
        #expect(!SafetyPolicy.matchesDestructive("Next"))
    }
}

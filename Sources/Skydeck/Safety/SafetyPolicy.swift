import Foundation

enum SafetyDecision: Sendable, Equatable {
    case allow
    case requiresApproval(reason: String)
    /// Refused outright: no approval can unlock it. Reserved for actions
    /// where one "yes" could wipe out everything the user has open.
    case deny(reason: String)
}

/// Heuristic guardrails in front of the executor. These are deliberately
/// conservative: when in doubt, ask the human.
enum SafetyPolicy {
    /// Words that usually indicate an irreversible or externally visible
    /// action when they appear on a button, menu item or link.
    static let destructiveTerms: [String] = [
        "delete", "remove", "erase", "trash", "discard", "destroy", "uninstall",
        "send", "submit", "publish", "post", "share", "transfer", "pay", "purchase",
        "buy", "checkout", "place order", "confirm", "accept", "allow", "grant",
        "revoke", "reset", "factory", "quit", "log out", "sign out", "shutdown",
        "restart", "install", "update", "overwrite", "replace", "drop"
    ]

    /// Apps where pressing Return commonly sends a message or email.
    static let messagingBundleHints: [String] = [
        "mail", "messages", "slack", "discord", "telegram", "whatsapp", "signal",
        "outlook", "spark", "mimestream", "superhuman", "teams", "zoom"
    ]

    static func decision(
        for action: AgentAction,
        snapshot: AXSnapshot?,
        confirmDestructive: Bool,
        requireShellApproval: Bool
    ) -> SafetyDecision {
        switch action {
        case .click(let elementID, _, _, let clickType):
            guard confirmDestructive else { return .allow }
            if let elementID, let element = snapshot?.element(id: elementID) {
                if matchesDestructive(element.displayName) || matchesDestructive(element.role) {
                    return .requiresApproval(
                        reason: "This looks like it could \(clickType == .right ? "open a destructive menu on" : "perform an irreversible action:") “\(element.displayName)” (\(element.role))."
                    )
                }
            }
            return .allow

        case .typeText(let text, let elementID):
            let target = elementID.flatMap { snapshot?.element(id: $0) } ?? snapshot?.focusedElement
            if let target {
                let haystack = [target.subrole, target.placeholder, target.label, target.title]
                    .compactMap { $0 }
                    .joined(separator: " ")
                    .lowercased()
                if haystack.contains("secure") || haystack.contains("password") {
                    return .requiresApproval(
                        reason: "“\(target.displayName)” looks like a secure field. Skydeck should never type passwords or secrets; approve only if this text is safe to enter."
                    )
                }
            }
            if looksLikeSecret(text) {
                return .requiresApproval(
                    reason: "The text looks like a secret (key, token or password). Approve only if you are sure it is safe to type into the frontmost app."
                )
            }
            return .allow

        case .pressKey(let combo):
            let normalized = combo.lowercased()
            let isReturn = normalized.contains("return") || normalized.contains("enter")
            let deletes = normalized.contains("delete") || normalized.contains("backspace")
            guard confirmDestructive else { return .allow }
            if deletes, snapshot?.bundleID == "com.apple.finder" {
                return .requiresApproval(
                    reason: "Deleting in Finder can permanently remove files. Review what is selected before approving."
                )
            }
            guard isReturn else { return .allow }
            if let bundle = snapshot?.bundleID?.lowercased(),
               messagingBundleHints.contains(where: { bundle.contains($0) }) {
                return .requiresApproval(
                    reason: "Pressing Return in \(snapshot?.appName ?? "this app") may send a message or email."
                )
            }
            return .allow

        case .runShell(let command):
            if isMassTermination(command) {
                return .deny(
                    reason: "This command can terminate every open app (or the machine) at once. Skydeck refuses bulk termination: close only the apps the user named, one at a time, with close_app or Cmd+Q in the frontmost app."
                )
            }
            if requireShellApproval {
                return .requiresApproval(reason: "Shell commands can change files or system state. Review the command before approving.")
            }
            return .allow

        case .drag, .scroll, .wait, .guideUser, .openApp, .closeApp, .openURL, .searchWeb, .finish:
            return .allow
        }
    }

    /// Shell one-liners that can quit everything at once. Deliberately
    /// broad: a false positive only costs the model a retry, while a false
    /// negative can close all of the user's work from one "approve".
    static func isMassTermination(_ command: String) -> Bool {
        let lower = command.lowercased()
        if lower.contains("killall") || lower.contains("pkill") { return true }
        if lower.range(of: #"\bkill\b[^\n]*(\-1\b|\$\(|`)"#, options: .regularExpression) != nil {
            return true
        }
        if lower.contains("osascript") {
            let quits = lower.contains("quit") || lower.contains("kill") || lower.contains("close")
            let broad = lower.contains("every") || lower.contains("all ") || lower.contains("process")
            if quits && broad { return true }
        }
        if lower.range(of: #"(^|[;&|]\s*)(sudo\s+)?(shutdown|reboot|halt)\b"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    static func matchesDestructive(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return destructiveTerms.contains { term in
            lowered.range(of: term, options: .regularExpression) != nil
        }
    }

    /// Conservative detector for credential-shaped strings.
    static func looksLikeSecret(_ text: String) -> Bool {
        let patterns = [
            "sk-[A-Za-z0-9_-]{16,}",
            "sk-or-v1-[A-Za-z0-9]{16,}",
            "ghp_[A-Za-z0-9]{20,}",
            "AKIA[0-9A-Z]{16}",
            "-----BEGIN [A-Z ]*PRIVATE KEY-----",
            "eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}"
        ]
        for pattern in patterns {
            if text.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }
}

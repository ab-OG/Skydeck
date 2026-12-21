import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum ExecutorError: Error, LocalizedError, Sendable, Equatable {
    case accessibilityPermissionDenied
    case elementNotFound(String)
    case applicationNotRunning
    case invalidKeyCombo(String)
    case invalidCoordinates
    case actionFailed(String)

    var errorDescription: String? {
        switch self {
        case .accessibilityPermissionDenied:
            return "Accessibility permission is required. Grant it in System Settings → Privacy & Security → Accessibility, then relaunch Skydeck."
        case .elementNotFound(let id):
            return "Element \(id) is no longer on screen. A fresh AX map will be provided."
        case .applicationNotRunning:
            return "The target application is no longer running."
        case .invalidKeyCombo(let combo):
            return "I don't recognize the key combo “\(combo)”."
        case .invalidCoordinates:
            return "The requested coordinates are outside the captured display."
        case .actionFailed(let message):
            return message
        }
    }
}

/// Reads the frontmost app's Accessibility tree and performs input through
/// AXUIElement first, CGEvent as the fallback. Everything is main-actor bound
/// because AXUIElement and CGEvent are not Sendable; each operation yields
/// between animation steps so the UI never stalls.
@MainActor
final class AccessibilityExecutor {
    private struct CachedElement {
        let element: AXUIElement
        let info: AXElementInfo
    }

    private var cache: [String: CachedElement] = [:]
    private var cacheSnapshotID: UUID?
    private var lastExternalApp: NSRunningApplication?
    /// Incremented per snapshot; appended to element IDs so an ID from an
    /// older observation can never silently resolve to a different element.
    private var snapshotGeneration = 0
    private let messagingTimeout: Float = 0.35
    private let maxElements = 110
    private let maxDepth = 14

    // MARK: Frontmost app

    /// The app the user is working in, ignoring Skydeck's own windows/menu bar.
    func targetApplication() -> NSRunningApplication? {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = frontmost
            return frontmost
        }
        if let lastExternalApp, !lastExternalApp.isTerminated {
            return lastExternalApp
        }
        return NSWorkspace.shared.runningApplications.first(where: {
            $0.activationPolicy == .regular
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier
        })
    }

    func targetApp() -> TargetApp? {
        guard let app = targetApplication() else { return nil }
        return TargetApp(pid: app.processIdentifier, name: app.localizedName ?? "Unknown", bundleID: app.bundleIdentifier)
    }

    static func hasAccessibilityPermission(promptIfNeeded: Bool = false) -> Bool {
        if AXIsProcessTrusted() { return true }
        if promptIfNeeded {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return false
    }

    // MARK: Snapshot

    /// Walks the frontmost app's focused window and returns a compact,
    /// token-efficient element map. Element IDs are only valid until the next
    /// snapshot, which mirrors how a human sees the current screen.
    func snapshot() -> AXSnapshot? {
        guard Self.hasAccessibilityPermission() else { return nil }
        guard let app = targetApplication() else { return nil }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)

        let window = (attribute(appElement, kAXFocusedWindowAttribute) as! AXUIElement?)
            ?? (attribute(appElement, kAXMainWindowAttribute) as! AXUIElement?)
        let windowFrame = window.flatMap(frame(of:))
        let windowTitle = window.flatMap { stringAttribute($0, kAXTitleAttribute) }

        cache.removeAll(keepingCapacity: true)
        snapshotGeneration += 1
        let generation = snapshotGeneration
        var elements: [AXElementInfo] = []
        var focusedID: String?
        var focusedRole: String?

        if let focusedElement = attribute(appElement, kAXFocusedUIElementAttribute) as! AXUIElement? {
            let focusedFrame = frame(of: focusedElement)
            let role = stringAttribute(focusedElement, kAXRoleAttribute) ?? "AXUnknown"
            focusedRole = role
            if let focusedFrame {
                let id = "e_focus.\(generation)"
                let info = makeInfo(
                    id: id,
                    element: focusedElement,
                    role: role,
                    frame: focusedFrame,
                    focused: true,
                    windowFrame: windowFrame
                )
                elements.append(info)
                cache[id] = CachedElement(element: focusedElement, info: info)
                focusedID = id
            }
        }

        if let window {
            var queue: [(element: AXUIElement, depth: Int)] = [(window, 0)]
            var visited = 0
            while !queue.isEmpty, elements.count < maxElements, visited < 600 {
                let (element, depth) = queue.removeFirst()
                visited += 1
                AXUIElementSetMessagingTimeout(element, messagingTimeout)

                if let elementFrame = frame(of: element),
                   elementFrame.width > 1, elementFrame.height > 1 {
                    let role = stringAttribute(element, kAXRoleAttribute) ?? ""
                    let actions = actionNames(of: element)
                    let isFocused = boolAttribute(element, kAXFocusedAttribute) ?? false
                    if shouldInclude(role: role, actions: actions, frame: elementFrame, windowFrame: windowFrame) {
                        let id = "e\(elements.count + 1).\(generation)"
                        let info = makeInfo(
                            id: id,
                            element: element,
                            role: role,
                            frame: elementFrame,
                            focused: isFocused,
                            windowFrame: windowFrame
                        )
                        elements.append(info)
                        cache[id] = CachedElement(element: element, info: info)
                        if isFocused, focusedID == nil {
                            focusedID = id
                            focusedRole = role
                        }
                    }
                }

                if depth < maxDepth {
                    let children = (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                    for child in children {
                        queue.append((child, depth + 1))
                    }
                }
            }
        }

        let snapshot = AXSnapshot(
            id: UUID(),
            appName: app.localizedName ?? "Unknown App",
            bundleID: app.bundleIdentifier,
            pid: pid,
            windowTitle: windowTitle,
            windowFrame: windowFrame.map(AXRect.init),
            focusedElementID: focusedID,
            focusedRole: focusedRole,
            elements: elements,
            capturedAt: Date()
        )
        cacheSnapshotID = snapshot.id
        return snapshot
    }

    private func shouldInclude(role: String, actions: [String], frame: CGRect, windowFrame: CGRect?) -> Bool {
        if let windowFrame, !frame.intersects(windowFrame) { return false }
        let interactiveRoles: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
            "AXMenuItem", "AXTextField", "AXTextArea", "AXComboBox", "AXSlider",
            "AXTabGroup", "AXTab", "AXLink", "AXDisclosureTriangle", "AXIncrementor",
            "AXColorWell", "AXSearchField", "AXTable", "AXRow", "AXCell", "AXOutline",
            "AXList", "AXScrollArea", "AXToolbar", "AXMenu", "AXSegmentedControl",
            "AXToggle", "AXSwitch", "AXStepper", "AXGrid"
        ]
        if interactiveRoles.contains(role) { return true }
        if !actions.isEmpty { return true }
        if role == "AXStaticText" { return false }
        if role == "AXGroup" { return false }
        return false
    }

    private func makeInfo(
        id: String,
        element: AXUIElement,
        role: String,
        frame: CGRect,
        focused: Bool,
        windowFrame: CGRect?
    ) -> AXElementInfo {
        let value = displayValue(of: element)
        let actions = actionNames(of: element).filter {
            ["AXPress", "AXShowMenu", "AXConfirm", "AXOpen", "AXIncrement", "AXDecrement"].contains($0)
        }
        return AXElementInfo(
            id: id,
            role: role.replacingOccurrences(of: "AX", with: ""),
            subrole: stringAttribute(element, kAXSubroleAttribute),
            title: clip(stringAttribute(element, kAXTitleAttribute)),
            label: clip(stringAttribute(element, kAXDescriptionAttribute)),
            value: clip(value),
            placeholder: clip(stringAttribute(element, kAXPlaceholderValueAttribute)),
            enabled: boolAttribute(element, kAXEnabledAttribute),
            focused: focused,
            frame: AXRect(frame),
            actions: actions.isEmpty ? nil : actions
        )
    }

    private func displayValue(of element: AXUIElement) -> String? {
        guard let raw = attribute(element, kAXValueAttribute) else { return nil }
        if let string = raw as? String { return string }
        if let number = raw as? NSNumber { return number.stringValue }
        return nil
    }

    // MARK: Element actions

    func click(elementID: String, expectedSnapshotID: UUID?, clickType: AgentAction.ClickType) throws {
        guard Self.hasAccessibilityPermission(promptIfNeeded: true) else {
            throw ExecutorError.accessibilityPermissionDenied
        }
        if let expectedSnapshotID, expectedSnapshotID != cacheSnapshotID {
            throw ExecutorError.elementNotFound(elementID)
        }
        guard let cached = cache[elementID], let elementFrame = cached.info.frame else {
            throw ExecutorError.elementNotFound(elementID)
        }
        if clickType == .single,
           cached.info.actions?.contains("AXPress") == true {
            let result = AXUIElementPerformAction(cached.element, kAXPressAction as CFString)
            if result == .success { return }
        }
        click(at: elementFrame.center, clickType: clickType)
    }

    func click(at point: CGPoint, clickType: AgentAction.ClickType) {
        let source = CGEventSource(stateID: .hidSystemState)
        warpCursor(to: point)
        let (downType, upType, button): (CGEventType, CGEventType, CGMouseButton)
        switch clickType {
        case .single, .double:
            (downType, upType, button) = (.leftMouseDown, .leftMouseUp, .left)
        case .right:
            (downType, upType, button) = (.rightMouseDown, .rightMouseUp, .right)
        }
        let repetitions = clickType == .double ? 2 : 1
        for repetition in 1...repetitions {
            let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button)
            let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button)
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(repetition))
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(repetition))
            down?.post(tap: .cghidEventTap)
            usleep(45_000)
            up?.post(tap: .cghidEventTap)
            if repetition < repetitions { usleep(70_000) }
        }
    }

    func type(text: String, elementID: String?, expectedSnapshotID: UUID?, clickType: AgentAction.ClickType) async throws {
        if let elementID {
            try click(elementID: elementID, expectedSnapshotID: expectedSnapshotID, clickType: .single)
            // Give focus a beat to settle before typing.
            try await Task.sleep(for: .milliseconds(80))
        }
        try await type(text: text)
    }

    func type(text: String) async throws {
        guard Self.hasAccessibilityPermission(promptIfNeeded: true) else {
            throw ExecutorError.accessibilityPermissionDenied
        }
        let source = CGEventSource(stateID: .hidSystemState)
        let units = Array(text.utf16)
        var offset = 0
        let chunkSize = 24
        while offset < units.count {
            let end = min(offset + chunkSize, units.count)
            var chunk = Array(units[offset..<end])
            let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
            down?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            down?.post(tap: .cghidEventTap)
            let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
            up?.post(tap: .cghidEventTap)
            offset = end
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    func pressKey(combo: String) throws {
        guard Self.hasAccessibilityPermission(promptIfNeeded: true) else {
            throw ExecutorError.accessibilityPermissionDenied
        }
        guard let parsed = KeyCombo.parse(combo) else {
            throw ExecutorError.invalidKeyCombo(combo)
        }
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: false)
        down?.flags = parsed.flags
        up?.flags = parsed.flags
        down?.post(tap: .cghidEventTap)
        usleep(12_000)
        up?.post(tap: .cghidEventTap)
    }

    func scroll(direction: AgentAction.ScrollDirection, amount: Int, at point: CGPoint?) async {
        if let point {
            warpCursor(to: point)
        }
        let source = CGEventSource(stateID: .hidSystemState)
        let chunks = max(min(amount / 40, 16), 1)
        let perChunk = amount / chunks
        for _ in 0..<chunks {
            var wheel1: Int32 = 0
            var wheel2: Int32 = 0
            switch direction {
            case .up: wheel1 = Int32(perChunk)
            case .down: wheel1 = Int32(-perChunk)
            case .left: wheel2 = Int32(perChunk)
            case .right: wheel2 = Int32(-perChunk)
            }
            let event = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: wheel1,
                wheel2: wheel2,
                wheel3: 0
            )
            event?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    func drag(from: CGPoint, to: CGPoint, motion: CursorMotion, speed: Double = 1.0) async {
        let source = CGEventSource(stateID: .hidSystemState)
        warpCursor(to: from)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left)
        down?.post(tap: .cghidEventTap)

        let steps = motion == .smooth ? 16 : 6
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let eased = 1 - pow(1 - t, 3)
            let point = CGPoint(
                x: from.x + (to.x - from.x) * eased,
                y: from.y + (to.y - from.y) * eased
            )
            let dragged = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left)
            dragged?.post(tap: .cghidEventTap)
            let base = motion == .smooth ? 14.0 : 6.0
            try? await Task.sleep(for: .milliseconds(Int(base / max(speed, 0.25))))
        }
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left)
        up?.post(tap: .cghidEventTap)
    }

    /// Moves the pointer visibly (eased) or instantly before acting, so the
    /// user can see where the agent is about to click.
    func moveCursor(to point: CGPoint, motion: CursorMotion, speed: Double = 1.0) async {
        switch motion {
        case .instant:
            warpCursor(to: point)
        case .smooth:
            let start = CGEvent(source: nil)?.location ?? point
            let steps = 10
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let eased = 1 - pow(1 - t, 3)
                let next = CGPoint(
                    x: start.x + (point.x - start.x) * eased,
                    y: start.y + (point.y - start.y) * eased
                )
                wakeCursor(to: next)
                try? await Task.sleep(for: .milliseconds(Int(10.0 / max(speed, 0.25))))
            }
            warpCursor(to: point)
        }
    }

    private func warpCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func wakeCursor(to point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
        move?.post(tap: .cghidEventTap)
    }

    func currentPointerLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    // MARK: AX helpers

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return result == .success ? value : nil
    }

    private func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        guard let raw = attribute(element, name) else { return nil }
        if let string = raw as? String { return string }
        if let number = raw as? NSNumber { return number.stringValue }
        return nil
    }

    private func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        (attribute(element, name) as? Bool)
    }

    private func actionNames(of element: AXUIElement) -> [String] {
        var names: CFArray?
        let result = AXUIElementCopyActionNames(element, &names)
        guard result == .success, let names = names as? [String] else { return [] }
        return names
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        guard let positionRaw = attribute(element, kAXPositionAttribute),
              let sizeRaw = attribute(element, kAXSizeAttribute),
              CFGetTypeID(positionRaw) == AXValueGetTypeID(),
              CFGetTypeID(sizeRaw) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRaw as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRaw as! AXValue, .cgSize, &size) else { return nil }
        guard size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func clip(_ text: String?, limit: Int = 120) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }
}

// MARK: - Key combos

struct KeyCombo: Sendable, Equatable {
    var keyCode: CGKeyCode
    var flags: CGEventFlags

    static func parse(_ raw: String) -> KeyCombo? {
        let pieces = raw
            .lowercased()
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: "⌥", with: "alt+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !pieces.isEmpty else { return nil }

        var flags: CGEventFlags = []
        var keyName: String?
        for piece in pieces {
            switch piece {
            case "cmd", "command", "super", "meta":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "alt", "option", "opt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                if keyName != nil { return nil }
                keyName = piece
            }
        }
        guard let keyName else { return nil }
        if keyName == "space" || keyName == " " {
            // "cmd+space" must remain a real shortcut, not a literal space.
        }
        guard let keyCode = KeyCodeMap.code(for: keyName) else { return nil }
        return KeyCombo(keyCode: keyCode, flags: flags)
    }
}

enum KeyCodeMap {
    private static let named: [String: CGKeyCode] = [
        "return": 36, "enter": 36, "tab": 48, "space": 49, "escape": 53, "esc": 53,
        "delete": 51, "backspace": 51, "forwarddelete": 117,
        "up": 126, "down": 125, "left": 123, "right": 124,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "minus": 27, "equal": 24, "leftbracket": 33, "rightbracket": 30,
        "backslash": 42, "semicolon": 41, "quote": 39, "comma": 43,
        "period": 47, "slash": 44, "grave": 50,
        "capslock": 57
    ]

    private static let letters: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26,
        "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40,
        "n": 45, "m": 46
    ]

    static func code(for name: String) -> CGKeyCode? {
        if let named = named[name] { return named }
        if name.count == 1, let character = name.first, let code = letters[character] {
            return code
        }
        return nil
    }
}

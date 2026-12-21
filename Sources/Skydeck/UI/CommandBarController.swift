import AppKit
import SwiftUI

/// Owns the floating command-bar panel and its focus choreography:
/// the bar is key while the user types, but steps out of the way (passive)
/// while the agent drives other apps so synthesized keystrokes never land in
/// Skydeck's own text field.
@MainActor
final class CommandBarController {
    private let state: AppState
    private var panel: CommandBarPanel?
    private var previousApp: NSRunningApplication?
    private lazy var hosting = NSHostingController(rootView: CommandBarView(state: state))

    private static let size = NSSize(width: 720, height: 240)

    init(state: AppState) {
        self.state = state
    }

    /// Wires the state's callbacks to this controller. Called once at launch.
    func connect() {
        state.onRequestCommandBar = { [weak self] in self?.show() }
        state.onToggleCommandBar = { [weak self] in self?.toggle() }
        state.onHideCommandBar = { [weak self] in self?.hide() }
        state.onHideCommandBarPassively = { [weak self] in self?.hide(stopVoice: false) }
        state.onAgentStarted = { [weak self] in self?.hide(stopVoice: false) }
        state.onApprovalResolved = { [weak self] in self?.hide(stopVoice: false) }
    }

    var isVisible: Bool { panel?.isVisible == true }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    /// Brings the bar forward and makes it key so the user can type.
    func show() {
        ensurePanel()
        rememberPreviousApp()
        position()
        guard let panel else { return }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        state.isCommandBarVisible = true
        state.commandBarDidShow()
        animateIn(panel)
    }

    /// Hides the bar. With `stopVoice` true (user closed the bar), any run
    /// started from it is aborted and the microphone returns to background
    /// wake-word listening. Agent events pass false so hands-free mode and
    /// on-screen annotations keep running.
    func hide(stopVoice: Bool = true) {
        panel?.orderOut(nil)
        state.isCommandBarVisible = false
        if stopVoice {
            state.commandBarDidHide()
        }
        restoreFocus()
    }

    /// Gives keyboard focus back to the app the user was in, but only if
    /// Skydeck is still the active app (a launched app may already have taken
    /// focus, and we must not pull it back).
    private func restoreFocus() {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier else {
            return
        }
        if let previousApp, !previousApp.isTerminated {
            previousApp.activate()
        } else {
            NSApp.deactivate()
        }
    }

    // MARK: Panel

    private func ensurePanel() {
        guard panel == nil else { return }
        let panel = CommandBarPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .none
        panel.onCancel = { [weak self] in self?.hide() }

        hosting.sizingOptions = []
        hosting.view.frame = NSRect(origin: .zero, size: Self.size)
        panel.contentViewController = hosting
        panel.setContentSize(Self.size)
        self.panel = panel
    }

    private func rememberPreviousApp() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, frontmost.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = frontmost
        }
    }

    private func position() {
        guard let panel, let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.midX - Self.size.width / 2,
            y: visible.maxY - Self.size.height - 28
        )
        panel.setFrameOrigin(origin)
    }

    private func animateIn(_ panel: NSPanel) {
        panel.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }
}

/// Borderless panel that can become key (for the text field) but never main,
/// and forwards Escape to `onCancel`.
final class CommandBarPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

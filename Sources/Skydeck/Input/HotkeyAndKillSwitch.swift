import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Global hotkeys without any third-party library:
/// - Control+Space toggles the command bar (registered for the app's lifetime).
/// - Escape is registered only while an agent run is active, so it is never
///   stolen from other apps. Two taps within one second abort the run.
/// - Moving the mouse or typing during a run pauses it (takeover), unless the
///   movement is the agent's own cursor animation or the user is answering an
///   approval card. The bar offers Resume / Stop.
@MainActor
final class HotkeyAndKillSwitch {
    static let shared = HotkeyAndKillSwitch()

    private enum HotKeyID: UInt32 {
        case toggleCommandBar = 1
        case escapeKillSwitch = 2
        case voiceMode = 3
    }

    private var toggleRef: EventHotKeyRef?
    private var voiceRef: EventHotKeyRef?
    private var escapeRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var lastToggle = Date.distantPast
    private var lastVoiceToggle = Date.distantPast
    private var lastEscape = Date.distantPast
    private var mouseWatchTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var lastWatchedPoint: CGPoint?
    private var isArmed = false
    /// Short grace after (re)arming so the click that pressed Resume, or the
    /// hand still resting on the mouse, does not immediately pause again.
    private var watchGraceUntil = Date.distantPast
    /// True while an approval card waits for the user. The mouse watch pauses
    /// then: moving the pointer to Approve/Deny is not a takeover.
    private var approvalPending = false

    /// True while Skydeck itself is animating the cursor or synthesizing
    /// input; the watch pauses so the agent never trips itself.
    var agentIsMovingCursor = false
    var onToggleCommandBar: (() -> Void)?
    var onToggleVoiceMode: (() -> Void)?
    var onAbort: (() -> Void)?
    /// The user moved the mouse or typed while the agent was working: pause
    /// the run (Skydive-style takeover) instead of killing it.
    var onTakeover: (() -> Void)?

    private var configured = false

    func start() {
        configureIfNeeded()
        registerToggleHotKey()
        registerVoiceHotKey()
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        carbonHotKeyHandler = { id in
            MainActor.assumeIsolated {
                HotkeyAndKillSwitch.shared.handle(hotKeyID: id)
            }
        }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            handleCarbonHotKeyEvent,
            1,
            &eventType,
            nil,
            &eventHandler
        )
    }

    private func registerToggleHotKey() {
        guard toggleRef == nil else { return }
        let hotKeyID = EventHotKeyID(signature: OSType(0x534B5944), id: HotKeyID.toggleCommandBar.rawValue) // 'SKYD'
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(controlKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &toggleRef
        )
    }

    private func handle(hotKeyID: UInt32) {
        switch HotKeyID(rawValue: hotKeyID) {
        case .toggleCommandBar:
            let now = Date()
            guard now.timeIntervalSince(lastToggle) > 0.25 else { return }
            lastToggle = now
            onToggleCommandBar?()
        case .voiceMode:
            let now = Date()
            guard now.timeIntervalSince(lastVoiceToggle) > 0.25 else { return }
            lastVoiceToggle = now
            onToggleVoiceMode?()
        case .escapeKillSwitch:
            let now = Date()
            if now.timeIntervalSince(lastEscape) <= 1.0 {
                lastEscape = .distantPast
                SkydeckLog.info("kill switch: double escape")
                abort()
            } else {
                lastEscape = now
            }
        case .none:
            break
        }
    }

    // MARK: Arming

    func armForRun() {
        guard !isArmed else { return }
        isArmed = true
        registerEscapeHotKey()
        startWatches()
    }

    func disarmAfterRun() {
        guard isArmed else { return }
        isArmed = false
        unregisterEscapeHotKey()
        stopWatches()
    }

    /// Stops watching input while the run is paused (the user is in control).
    func suspendWatches() {
        stopWatches()
    }

    /// Restarts the watches when a paused run resumes.
    func resumeWatches() {
        guard isArmed else { return }
        startWatches()
    }

    private func startWatches() {
        watchGraceUntil = Date().addingTimeInterval(1.2)
        startMouseWatch()
        startKeyWatch()
    }

    private func stopWatches() {
        stopMouseWatch()
        stopKeyWatch()
    }

    /// Called by the agent loop around cursor automation so the mouse watch
    /// doesn't mistake the agent's own movement for the user grabbing control.
    func setAgentActing(_ acting: Bool) {
        agentIsMovingCursor = acting
        if !acting {
            lastWatchedPoint = CGEvent(source: nil)?.location
        }
    }

    /// Called while an approval card is pending. Any pointer movement while
    /// the user aims for Approve/Deny must not abort the run.
    func setApprovalPending(_ pending: Bool) {
        approvalPending = pending
        lastWatchedPoint = CGEvent(source: nil)?.location
    }

    private func registerVoiceHotKey() {
        guard voiceRef == nil else { return }
        let hotKeyID = EventHotKeyID(signature: OSType(0x534B5944), id: HotKeyID.voiceMode.rawValue)
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &voiceRef
        )
    }

    private func registerEscapeHotKey() {
        guard escapeRef == nil else { return }
        let hotKeyID = EventHotKeyID(signature: OSType(0x534B5944), id: HotKeyID.escapeKillSwitch.rawValue)
        RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &escapeRef
        )
    }

    private func unregisterEscapeHotKey() {
        if let escapeRef {
            UnregisterEventHotKey(escapeRef)
            self.escapeRef = nil
        }
        lastEscape = .distantPast
    }

    // MARK: Mouse watch

    private func startMouseWatch() {
        stopMouseWatch()
        lastWatchedPoint = CGEvent(source: nil)?.location
        mouseWatchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, self.isArmed else { return }
                guard !self.agentIsMovingCursor else {
                    self.lastWatchedPoint = CGEvent(source: nil)?.location
                    continue
                }
                if self.approvalPending || Date() < self.watchGraceUntil {
                    // The user is answering the approval card or just pressed
                    // Resume; keep the baseline fresh so movement is not
                    // judged later.
                    self.lastWatchedPoint = CGEvent(source: nil)?.location
                    continue
                }
                let current = CGEvent(source: nil)?.location ?? .zero
                if let previous = self.lastWatchedPoint, current.distance(to: previous) > 18 {
                    SkydeckLog.info("takeover: physical mouse movement")
                    self.onTakeover?()
                    return
                }
            }
        }
    }

    /// Typing in another app is the keyboard equivalent of grabbing the
    /// mouse. Modifier shortcuts are ignored (they are usually the user
    /// driving Skydeck itself), and Escape belongs to the abort path.
    private func startKeyWatch() {
        stopKeyWatch()
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard event.keyCode != 53 else { return }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard !flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return }
            Task { @MainActor in
                guard let self, self.isArmed, !self.agentIsMovingCursor, !self.approvalPending else { return }
                SkydeckLog.info("takeover: user typed")
                self.onTakeover?()
            }
        }
    }

    private func stopKeyWatch() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func stopMouseWatch() {
        mouseWatchTask?.cancel()
        mouseWatchTask = nil
        lastWatchedPoint = nil
    }

    private func abort() {
        onAbort?()
    }

    func stop() {
        disarmAfterRun()
        if let toggleRef {
            UnregisterEventHotKey(toggleRef)
            self.toggleRef = nil
        }
        if let voiceRef {
            UnregisterEventHotKey(voiceRef)
            self.voiceRef = nil
        }
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }
}

// MARK: - Carbon bridge

/// Carbon's C callback cannot capture Swift state, so the handler lives in a
/// single main-thread-only global set during configuration.
private nonisolated(unsafe) var carbonHotKeyHandler: ((UInt32) -> Void)?

private func handleCarbonHotKeyEvent(
    _ handler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else { return status }
    carbonHotKeyHandler?(hotKeyID.id)
    return noErr
}

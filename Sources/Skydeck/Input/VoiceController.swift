import AVFoundation
import Foundation
import Observation
import Speech

/// Events produced by the recognition task on an arbitrary queue.
enum VoiceEvent: Sendable, Equatable {
    case partial(String)
    case final(String)
    case failure(String)
}

/// Lock-protected holder for the current recognition request. The audio tap
/// runs on a realtime audio thread and must never touch main-actor state.
private final class AudioRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let request = self.request
        lock.unlock()
        request?.append(buffer)
    }

    func endAudio() {
        lock.lock()
        let request = self.request
        self.request = nil
        lock.unlock()
        request?.endAudio()
    }
}

/// Lock-protected holder for the active recognition task so it can be
/// cancelled from the main actor without crossing isolation with a
/// non-Sendable value.
private final class RecognitionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?

    func set(_ task: SFSpeechRecognitionTask?) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        let task = self.task
        self.task = nil
        lock.unlock()
        task?.cancel()
    }
}

/// Continuous voice mode built on Apple's `SFSpeechRecognizer`: no model
/// download, no extra network client, no cost. Every finished utterance is
/// handed to `onUtterance`, and listening restarts automatically so the user
/// can chain commands ("Skydeck, open Chrome", "Skydeck, search for …").
///
/// Endpointing: we do not wait for `result.isFinal` (which can take many
/// seconds or never arrive during continuous audio). After ~1 second of
/// stable partial transcript the utterance is submitted, the recognition task
/// is cancelled and a fresh one starts. A duplicate guard discards the late
/// final callback for the same utterance.
///
/// Every callback that macOS delivers off the main thread is created inside a
/// `nonisolated` helper. That matters in Swift 6: closures written directly in
/// a main-actor method inherit main-actor isolation, and the runtime traps
/// (EXC_BREAKPOINT / dispatch_assert_queue_fail) when the framework calls them
/// from a background queue.
@MainActor
@Observable
final class VoiceController {
    enum VoiceError: Error, LocalizedError, Sendable {
        case speechPermissionDenied
        case microphonePermissionDenied
        case recognizerUnavailable
        case onDeviceUnavailable
        case audioEngineFailed(String)

        var errorDescription: String? {
            switch self {
            case .speechPermissionDenied:
                return "Speech Recognition permission is required. Grant it in System Settings → Privacy & Security → Speech Recognition."
            case .microphonePermissionDenied:
                return "Microphone permission is required. Grant it in System Settings → Privacy & Security → Microphone."
            case .recognizerUnavailable:
                return "No speech recognizer is available for this locale."
            case .onDeviceUnavailable:
                return "On-device recognition is unavailable for this locale; voice mode was not started."
            case .audioEngineFailed(let message):
                return "Audio input failed: \(message)"
            }
        }
    }

    private let recognizer: SFSpeechRecognizer?
    @ObservationIgnored private let localeIdentifier: String

    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private let requestBox = AudioRequestBox()
    @ObservationIgnored private let taskBox = RecognitionTaskBox()
    @ObservationIgnored private var wantsToListen = false
    @ObservationIgnored private var restartTask: Task<Void, Never>?
    @ObservationIgnored private var endpointTask: Task<Void, Never>?
    @ObservationIgnored private var consecutiveFailures = 0
    /// Bumped whenever a recognition session is replaced. Callbacks carry the
    /// generation they were created in, so late results from an old session can
    /// never leak into the next utterance (no need to deafen the microphone).
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var lastSubmittedText = ""
    @ObservationIgnored private var lastSubmittedAt = Date.distantPast
    @ObservationIgnored private var useOnDevice = true
    @ObservationIgnored private var preferOnDevice = true

    /// Latest partial transcript, shown live in the command bar.
    private(set) var transcript: String = ""
    private(set) var isListening = false
    /// True when recognition runs locally on this Mac (no audio leaves it).
    private(set) var isUsingOnDevice = true
    /// True when Apple's speech service is being used as a fallback.
    private(set) var isUsingServerFallback = false

    @ObservationIgnored var onUtterance: ((String) -> Void)?
    @ObservationIgnored var onError: ((String) -> Void)?

    init(locale: Locale? = nil) {
        let preferred = locale ?? Locale.current
        var candidates: [Locale] = [preferred]
        if preferred.identifier.lowercased() != "en-us" {
            candidates.append(Locale(identifier: "en-US"))
        }
        if preferred.identifier.lowercased() != "en-gb" {
            candidates.append(Locale(identifier: "en-GB"))
        }
        var picked: SFSpeechRecognizer?
        var pickedLocale = preferred
        for candidate in candidates {
            guard let recognizer = SFSpeechRecognizer(locale: candidate) else { continue }
            if picked == nil {
                picked = recognizer
                pickedLocale = candidate
            }
            if recognizer.supportsOnDeviceRecognition {
                picked = recognizer
                pickedLocale = candidate
                break
            }
        }
        self.recognizer = picked
        self.localeIdentifier = pickedLocale.identifier
    }

    // MARK: Permissions

    var hasPermissions: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
            && AVAudioApplication.shared.recordPermission == .granted
    }

    /// Human-readable recognizer facts for `--doctor` / `--selftest`.
    var diagnostics: String {
        let supported = recognizer?.supportsOnDeviceRecognition ?? false
        let available = recognizer?.isAvailable ?? false
        let locale = Locale.current.identifier
        return "systemLocale=\(locale) picked=\(localeIdentifier) onDeviceSupported=\(supported) available=\(available)"
    }

    func requestPermissions() async -> Bool {
        let speech = await Self.requestSpeechAuthorization()
        guard speech else { return false }
        return await Self.requestMicrophoneAuthorization()
    }

    /// Nonisolated so the completion handler does not inherit main-actor
    /// isolation; the framework invokes it on a private queue.
    nonisolated private static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    nonisolated private static func requestMicrophoneAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    // MARK: Voice mode

    /// Starts continuous listening. If `preferOnDevice` is true and the
    /// recognizer supports it, audio stays on this Mac; otherwise Apple's
    /// speech service is used so voice still works.
    func startContinuous(preferOnDevice: Bool = true) throws {
        guard !wantsToListen else { return }
        guard let recognizer else { throw VoiceError.recognizerUnavailable }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw VoiceError.speechPermissionDenied
        }
        guard AVAudioApplication.shared.recordPermission == .granted else {
            throw VoiceError.microphonePermissionDenied
        }

        self.preferOnDevice = preferOnDevice
        useOnDevice = preferOnDevice && recognizer.supportsOnDeviceRecognition
        isUsingOnDevice = useOnDevice
        isUsingServerFallback = !useOnDevice

        wantsToListen = true
        consecutiveFailures = 0
        do {
            try Self.startEngine(engine: audioEngine, requestBox: requestBox)
        } catch {
            wantsToListen = false
            throw error
        }
        isListening = true
        beginSession()
        SkydeckLog.info("voice started locale=\(localeIdentifier) onDevice=\(useOnDevice)")
    }

    /// Stops listening, tears down the engine and returns any pending text.
    @discardableResult
    func stop() -> String {
        wantsToListen = false
        sessionGeneration += 1
        restartTask?.cancel()
        restartTask = nil
        endpointTask?.cancel()
        endpointTask = nil
        taskBox.cancel()
        requestBox.endAudio()
        Self.stopEngine(engine: audioEngine)
        isListening = false
        let text = transcript
        transcript = ""
        if text.isEmpty { SkydeckLog.info("voice stopped") } else { SkydeckLog.info("voice stopped with pending text") }
        return text
    }

    func cancel() {
        _ = stop()
    }

    // MARK: Sessions

    private func beginSession() {
        guard wantsToListen, let recognizer else { return }
        consecutiveFailures = 0
        taskBox.cancel()
        sessionGeneration += 1
        let generation = sessionGeneration
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = useOnDevice
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.contextualStrings = [
            "Skydeck", "OpenRouter", "WhatsApp", "Chrome", "Safari", "Spotify",
            "Telegram", "Slack", "YouTube", "Gmail", "Google", "Finder", "terminal"
        ]
        requestBox.set(request)

        let sink: @Sendable (VoiceEvent) -> Void = { [weak self] event in
            Task { @MainActor in
                self?.handle(event, generation: generation)
            }
        }
        Self.startRecognition(
            recognizer: recognizer,
            request: request,
            taskBox: taskBox,
            sink: sink
        )
    }

    /// Nonisolated: the result handler is invoked on an arbitrary queue.
    nonisolated private static func startRecognition(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        taskBox: RecognitionTaskBox,
        sink: @escaping @Sendable (VoiceEvent) -> Void
    ) {
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                sink(result.isFinal ? .final(text) : .partial(text))
            }
            if let error {
                let ns = error as NSError
                sink(.failure("\(ns.domain) \(ns.code): \(ns.localizedDescription)"))
            }
        }
        taskBox.set(task)
    }

    private func handle(_ event: VoiceEvent, generation: Int) {
        guard wantsToListen, generation == sessionGeneration else { return }
        switch event {
        case .partial(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            consecutiveFailures = 0
            // Only restart the endpoint timer when the transcript actually
            // changed; repeated identical partials must not delay it forever.
            if trimmed != transcript {
                transcript = trimmed
                scheduleEndpoint(for: trimmed)
            }

        case .final(let text):
            finalizeUtterance(text)

        case .failure(let message):
            if Self.isBenign(message) {
                scheduleRestart()
                return
            }
            transcript = ""
            consecutiveFailures += 1
            SkydeckLog.error("voice failure (\(consecutiveFailures)): \(message)")
            // If on-device recognition keeps failing even though it claimed
            // support, fall back to Apple's service once before giving up.
            if useOnDevice && consecutiveFailures >= 2 {
                useOnDevice = false
                isUsingOnDevice = false
                isUsingServerFallback = true
                consecutiveFailures = 0
                SkydeckLog.info("voice falling back to server recognition")
                scheduleRestart()
                return
            }
            if consecutiveFailures > 4 {
                stop()
                onError?(message)
            } else {
                scheduleRestart()
            }
        }
    }

    /// How long a stable transcript must sit still before it counts as the end
    /// of an utterance. A trailing comma or conjunction usually means the
    /// sentence is continuing ("open WhatsApp, text Alex"), so those get a
    /// longer grace period instead of being split into two commands.
    nonisolated static func endpointDelay(for text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let last = trimmed.last else { return 700 }
        if last == "," || last == ";" || last == ":" { return 1400 }
        let conjunctions = [" and", " then", " to", " with", " or", " plus"]
        if conjunctions.contains(where: { trimmed.hasSuffix($0) }) { return 1400 }
        return 700
    }

    private func scheduleEndpoint(for text: String) {
        endpointTask?.cancel()
        let delay = Self.endpointDelay(for: text)
        endpointTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard let self, !Task.isCancelled, self.wantsToListen else { return }
            guard self.transcript == text else { return }
            self.finalizeUtterance(text)
        }
    }

    private func finalizeUtterance(_ raw: String) {
        endpointTask?.cancel()
        endpointTask = nil
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        transcript = ""

        // Invalidate late callbacks from the session that just ended, then open
        // a fresh one immediately: the microphone never goes deaf between
        // sentences, so a quick follow-up ("…, text Alex") is still heard.
        taskBox.cancel()
        sessionGeneration += 1
        guard wantsToListen else {
            requestBox.endAudio()
            return
        }
        beginSession()
        guard !text.isEmpty else { return }

        let normalized = text.lowercased()
        let now = Date()
        if normalized == lastSubmittedText, now.timeIntervalSince(lastSubmittedAt) < 3.0 {
            return
        }
        lastSubmittedText = normalized
        lastSubmittedAt = now
        consecutiveFailures = 0
        SkydeckLog.info("voice utterance chars=\(text.count)")
        onUtterance?(text)
    }

    private func scheduleRestart() {
        restartTask?.cancel()
        taskBox.cancel()
        requestBox.endAudio()
        sessionGeneration += 1
        guard wantsToListen else { return }
        restartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.wantsToListen, !Task.isCancelled else { return }
            self.beginSession()
        }
    }

    private static func isBenign(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("no speech") || lower.contains("not recognized")
            || lower.contains("cancel") || lower.contains("interrupt")
            || lower.contains("busy") {
            return true
        }
        // 1110 = no speech detected, 1101 = no speech, 203/216 = cancelled/aborted.
        for code in [" 1110:", " 1101:", " 203:", " 216:", " 301:"] where message.contains(code) {
            return true
        }
        return false
    }

    // MARK: Audio engine

    /// Nonisolated: the tap block runs on a realtime audio thread.
    nonisolated private static func startEngine(
        engine: AVAudioEngine,
        requestBox: AudioRequestBox
    ) throws {
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceError.audioEngineFailed("No microphone input is available.")
        }
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            requestBox.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw VoiceError.audioEngineFailed(error.localizedDescription)
        }
    }

    nonisolated private static func stopEngine(engine: AVAudioEngine) {
        if engine.isRunning {
            engine.stop()
        }
        engine.inputNode.removeTap(onBus: 0)
    }
}

import Foundation
import Observation

/// UserDefaults keys, grouped so Settings and tests share one source of truth.
enum SettingsKeys {
    static let baseURL = "skydeck.baseURL"
    static let modelID = "skydeck.modelID"
    static let presetID = "skydeck.presetID"
    static let fps = "skydeck.fps"
    static let jpegQuality = "skydeck.jpegQuality"
    static let maxImageWidth = "skydeck.maxImageWidth"
    static let changeThreshold = "skydeck.changeThreshold"
    static let cursorMotion = "skydeck.cursorMotion"
    static let cursorSpeed = "skydeck.cursorSpeed"
    static let customInstructions = "skydeck.customInstructions"
    static let alwaysListen = "skydeck.alwaysListen"
    static let requireWakeWord = "skydeck.requireWakeWord"
    static let preferOnDevice = "skydeck.preferOnDevice"
    static let apiKeyConfigured = "skydeck.apiKeyConfigured"
    static let confirmDestructive = "skydeck.confirmDestructive"
    static let requireShellApproval = "skydeck.requireShellApproval"
    static let fallbackProviders = "skydeck.fallbackProviders"
    static let useLocalModel = "skydeck.useLocalModel"
    static let approvalSound = "skydeck.approvalSound"
    static let maxSteps = "skydeck.maxSteps"
    static let includeAccessibility = "skydeck.includeAccessibility"
    static let dailyRequestCount = "skydeck.dailyRequestCount"
    static let dailyRequestDay = "skydeck.dailyRequestDay"
    static let lastFreeLimit = "skydeck.lastFreeLimit"
    static let lastFreeUsed = "skydeck.lastFreeUsed"
    static let lastFreeUsage = "skydeck.lastFreeUsage"
}

/// Main-actor observable app settings. Each mutable property persists itself
/// to UserDefaults immediately so a crash never loses configuration.
@MainActor
@Observable
final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults: UserDefaults
    private let credentials: CredentialStore

    var baseURL: String {
        didSet { defaults.set(baseURL, forKey: SettingsKeys.baseURL) }
    }
    var modelID: String {
        didSet { defaults.set(modelID, forKey: SettingsKeys.modelID) }
    }
    var presetID: String {
        didSet { defaults.set(presetID, forKey: SettingsKeys.presetID) }
    }

    // MARK: Capture tuning
    var framesPerSecond: Double {
        didSet { defaults.set(framesPerSecond, forKey: SettingsKeys.fps) }
    }
    var jpegQuality: Double {
        didSet { defaults.set(jpegQuality, forKey: SettingsKeys.jpegQuality) }
    }
    var maxImageWidth: Int {
        didSet { defaults.set(maxImageWidth, forKey: SettingsKeys.maxImageWidth) }
    }
    var changeThreshold: Double {
        didSet { defaults.set(changeThreshold, forKey: SettingsKeys.changeThreshold) }
    }

    // MARK: Behavior
    var cursorMotion: CursorMotion {
        didSet { defaults.set(cursorMotion.rawValue, forKey: SettingsKeys.cursorMotion) }
    }
    /// 0.5 = slow and easy to follow, 2.0 = fast. Multiplies cursor animation speed.
    var cursorSpeed: Double {
        didSet { defaults.set(cursorSpeed, forKey: SettingsKeys.cursorSpeed) }
    }
    /// Free-form user rules appended to the system prompt on every run.
    var customInstructions: String {
        didSet { defaults.set(customInstructions, forKey: SettingsKeys.customInstructions) }
    }
    /// Listen in the background for "Skydeck …" commands from launch. Turning
    /// this off still allows one-touch voice with ⌥Space or the mic button.
    var alwaysListen: Bool {
        didSet { defaults.set(alwaysListen, forKey: SettingsKeys.alwaysListen) }
    }
    /// Background listening only acts when the sentence starts with
    /// "Skydeck". Off restores the heuristic (clear imperative sentences run).
    var requireWakeWord: Bool {
        didSet { defaults.set(requireWakeWord, forKey: SettingsKeys.requireWakeWord) }
    }
    /// Use Apple's on-device recognizer when the locale supports it; if not,
    /// fall back to Apple's speech service so voice still works.
    var preferOnDevice: Bool {
        didSet { defaults.set(preferOnDevice, forKey: SettingsKeys.preferOnDevice) }
    }
    var confirmDestructive: Bool {
        didSet { defaults.set(confirmDestructive, forKey: SettingsKeys.confirmDestructive) }
    }
    var requireShellApproval: Bool {
        didSet { defaults.set(requireShellApproval, forKey: SettingsKeys.requireShellApproval) }
    }
    /// Extra providers tried when the primary one fails. Keys live in the
    /// credential file under per-provider accounts.
    var fallbacks: [FallbackProviderConfig] {
        didSet {
            if let data = try? JSONEncoder().encode(fallbacks) {
                defaults.set(data, forKey: SettingsKeys.fallbackProviders)
            }
        }
    }
    /// Prefer Apple's on-device model when this Mac supports it: free and
    /// private, with automatic fallback to the providers above on error.
    var useLocalModel: Bool {
        didSet { defaults.set(useLocalModel, forKey: SettingsKeys.useLocalModel) }
    }
    /// Play a short ping when an approval card appears, so a hands-free user
    /// notices it without looking at the screen.
    var approvalSound: Bool {
        didSet { defaults.set(approvalSound, forKey: SettingsKeys.approvalSound) }
    }
    var maxSteps: Int {
        didSet { defaults.set(maxSteps, forKey: SettingsKeys.maxSteps) }
    }
    var includeAccessibility: Bool {
        didSet { defaults.set(includeAccessibility, forKey: SettingsKeys.includeAccessibility) }
    }

    // MARK: Session counters (persisted, reset daily)
    private(set) var sessionRequests: Int = 0
    private(set) var sessionPromptTokens: Int = 0
    private(set) var sessionCompletionTokens: Int = 0
    private(set) var lastRequestAt: Date?
    private(set) var lastRateLimit: RateLimitInfo?
    private(set) var lastFreeTierUsage: FreeTierUsage?
    private(set) var freeTierProbeMessage: String?

    var sessionTokens: Int { sessionPromptTokens + sessionCompletionTokens }

    var captureConfiguration: CaptureConfiguration {
        CaptureConfiguration(
            maxImageWidth: maxImageWidth,
            jpegQuality: jpegQuality,
            framesPerSecond: framesPerSecond,
            changeThreshold: changeThreshold
        )
    }

    var chatEndpoint: URL? {
        chatEndpoint(forBaseURL: baseURL)
    }

    /// Joins a base URL with the chat-completions path. Shared by the primary
    /// provider and the fallback providers.
    func chatEndpoint(forBaseURL raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        if url.path.hasSuffix("/chat/completions") {
            return url
        }
        return url.appendingPathComponent("chat/completions")
    }

    var keyEndpoint: URL? {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.host?.lowercased() == ProviderCatalog.openRouterHost else { return nil }
        let root = url.path.hasSuffix("/chat/completions") ? url.deletingLastPathComponent() : url
        return root.appendingPathComponent("key")
    }

    /// Observable mirror of "a key is saved". Backed by UserDefaults so the
    /// UI can render without touching disk; reconciled with the credential
    /// file at launch. The secret itself is only read when a request is made.
    private(set) var hasStoredAPIKey: Bool
    /// Observable mirror of which fallback provider keys exist on disk.
    private(set) var fallbackKeyPresence: [String: Bool] = [:]

    var apiKey: String? {
        get {
            let outcome = credentials.loadDetailed()
            if let failure = outcome.failure {
                lastCredentialError = failure
            }
            return outcome.value
        }
        set {
            do {
                if let newValue, !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try credentials.save(newValue)
                    hasStoredAPIKey = true
                    defaults.set(true, forKey: SettingsKeys.apiKeyConfigured)
                    lastCredentialError = nil
                } else {
                    try credentials.delete()
                    hasStoredAPIKey = false
                    defaults.set(false, forKey: SettingsKeys.apiKeyConfigured)
                    lastCredentialError = nil
                }
            } catch {
                lastCredentialError = error.localizedDescription
            }
        }
    }

    private(set) var lastCredentialError: String?

    /// Clears a previous error before a fresh read so callers can tell
    /// "no key saved" apart from "the key file is unreadable".
    func prepareForCredentialRead() {
        lastCredentialError = nil
    }

    /// Makes the in-memory mirror match what is actually on disk. Cheap and
    /// silent; called once at launch.
    func reconcileAPIKeyState() {
        let exists = credentials.hasSecret()
        if defaults.bool(forKey: SettingsKeys.apiKeyConfigured) != exists {
            defaults.set(exists, forKey: SettingsKeys.apiKeyConfigured)
        }
        hasStoredAPIKey = exists
        if !exists { lastCredentialError = nil }
        refreshFallbackKeyPresence()
    }

    // MARK: Fallback provider keys

    func refreshFallbackKeyPresence() {
        var next: [String: Bool] = [:]
        for provider in FallbackProvider.allCases {
            next[provider.rawValue] = credentials.hasSecret(account: provider.credentialAccount)
        }
        fallbackKeyPresence = next
    }

    func hasFallbackAPIKey(_ provider: FallbackProvider) -> Bool {
        fallbackKeyPresence[provider.rawValue] ?? false
    }

    var hasAnyFallbackKey: Bool {
        fallbackKeyPresence.values.contains(true)
    }

    /// A fallback key that will actually be used: the provider is enabled.
    var hasEnabledFallbackKey: Bool {
        fallbacks.contains { $0.enabled && hasFallbackAPIKey($0.provider) }
    }

    /// True when the agent has at least one usable key, primary or fallback.
    var hasAnyProviderKey: Bool {
        hasStoredAPIKey || hasEnabledFallbackKey
    }

    /// Reads a fallback key only when a request is actually made.
    func fallbackAPIKey(_ provider: FallbackProvider) -> String? {
        credentials.loadDetailed(account: provider.credentialAccount).value
    }

    func setFallbackAPIKey(_ provider: FallbackProvider, _ value: String?) {
        do {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try credentials.save(value, account: provider.credentialAccount)
                fallbackKeyPresence[provider.rawValue] = true
            } else {
                try credentials.delete(account: provider.credentialAccount)
                fallbackKeyPresence[provider.rawValue] = false
            }
            lastCredentialError = nil
            SkydeckLog.info("fallback key \(value == nil ? "cleared" : "saved") provider=\(provider.rawValue)")
        } catch {
            lastCredentialError = error.localizedDescription
        }
    }

    func fallbackEndpoint(_ provider: FallbackProvider) -> URL? {
        chatEndpoint(forBaseURL: provider.defaultBaseURL)
    }

    /// Trusts that a key exists (e.g. after a successful request) without
    /// reading the file.
    func markAPIKeyConfigured() {
        guard !hasStoredAPIKey else { return }
        hasStoredAPIKey = true
        defaults.set(true, forKey: SettingsKeys.apiKeyConfigured)
    }

    /// Clears the mirror after the user deletes the key or a read fails.
    func markAPIKeyMissing() {
        guard hasStoredAPIKey else { return }
        hasStoredAPIKey = false
        defaults.set(false, forKey: SettingsKeys.apiKeyConfigured)
    }

    init(defaults: UserDefaults = .standard, credentials: CredentialStore = .live) {
        self.defaults = defaults
        self.credentials = credentials
        baseURL = defaults.string(forKey: SettingsKeys.baseURL) ?? ProviderCatalog.openRouterBaseURL
        // DeepSeek V4.1 Flash is the default: the free vision models are
        // frequently rate-limited or down upstream, which made the agent look
        // broken. Free presets stay available in Settings → Models.
        modelID = defaults.string(forKey: SettingsKeys.modelID) ?? ModelPreset.deepSeekFlash.modelID
        presetID = defaults.string(forKey: SettingsKeys.presetID) ?? ModelPreset.deepSeekFlash.id
        let storedFPS = defaults.double(forKey: SettingsKeys.fps)
        framesPerSecond = storedFPS == 0 ? 1.0 : min(max(storedFPS, 0.5), 2.0)
        let storedQuality = defaults.double(forKey: SettingsKeys.jpegQuality)
        jpegQuality = storedQuality == 0 ? 0.55 : min(max(storedQuality, 0.2), 0.9)
        let storedWidth = defaults.integer(forKey: SettingsKeys.maxImageWidth)
        maxImageWidth = storedWidth == 0 ? 1024 : min(max(storedWidth, 512), 1920)
        let storedThreshold = defaults.double(forKey: SettingsKeys.changeThreshold)
        changeThreshold = storedThreshold == 0 ? 0.015 : min(max(storedThreshold, 0.0), 0.2)
        cursorMotion = CursorMotion(rawValue: defaults.string(forKey: SettingsKeys.cursorMotion) ?? "") ?? .smooth
        let storedSpeed = defaults.double(forKey: SettingsKeys.cursorSpeed)
        cursorSpeed = storedSpeed == 0 ? 1.0 : min(max(storedSpeed, 0.25), 3.0)
        customInstructions = defaults.string(forKey: SettingsKeys.customInstructions) ?? ""
        alwaysListen = defaults.object(forKey: SettingsKeys.alwaysListen) as? Bool ?? true
        requireWakeWord = defaults.object(forKey: SettingsKeys.requireWakeWord) as? Bool ?? true
        preferOnDevice = defaults.object(forKey: SettingsKeys.preferOnDevice) as? Bool ?? true
        confirmDestructive = defaults.object(forKey: SettingsKeys.confirmDestructive) as? Bool ?? true
        requireShellApproval = defaults.object(forKey: SettingsKeys.requireShellApproval) as? Bool ?? true
        if let data = defaults.data(forKey: SettingsKeys.fallbackProviders),
           let decoded = try? JSONDecoder().decode([FallbackProviderConfig].self, from: data) {
            fallbacks = decoded
        } else {
            fallbacks = FallbackProviderConfig.defaults
        }
        useLocalModel = defaults.object(forKey: SettingsKeys.useLocalModel) as? Bool ?? true
        approvalSound = defaults.object(forKey: SettingsKeys.approvalSound) as? Bool ?? true
        let storedSteps = defaults.integer(forKey: SettingsKeys.maxSteps)
        maxSteps = storedSteps == 0 ? 60 : min(max(storedSteps, 5), 300)
        includeAccessibility = defaults.object(forKey: SettingsKeys.includeAccessibility) as? Bool ?? true
        hasStoredAPIKey = defaults.bool(forKey: SettingsKeys.apiKeyConfigured)
        rollDailyCounterIfNeeded()
        if let data = defaults.data(forKey: SettingsKeys.lastFreeUsage),
           let saved = try? JSONDecoder().decode(FreeTierUsage.self, from: data) {
            lastFreeTierUsage = saved
        } else {
            let limit = defaults.integer(forKey: SettingsKeys.lastFreeLimit)
            let used = defaults.integer(forKey: SettingsKeys.lastFreeUsed)
            if limit > 0 {
                lastFreeTierUsage = FreeTierUsage(used: used, limit: limit, remaining: max(limit - used, 0))
            }
        }
        refreshFallbackKeyPresence()
    }

    func apply(preset: ModelPreset) {
        presetID = preset.id
        if preset.tier != .custom {
            modelID = preset.modelID
        }
    }

    // MARK: Daily local request counter

    private var todayKey: String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func rollDailyCounterIfNeeded() {
        let storedDay = defaults.string(forKey: SettingsKeys.dailyRequestDay)
        if storedDay != todayKey {
            defaults.set(todayKey, forKey: SettingsKeys.dailyRequestDay)
            defaults.set(0, forKey: SettingsKeys.dailyRequestCount)
        }
        dailyRequestCount = defaults.integer(forKey: SettingsKeys.dailyRequestCount)
    }

    private(set) var dailyRequestCount: Int = 0

    var dailyRequestLimit: Int {
        lastFreeTierUsage?.limit ?? ProviderCatalog.defaultFreeDailyAllowance
    }

    var dailyRequestsRemaining: Int? {
        if let usage = lastFreeTierUsage {
            return usage.remaining ?? max(usage.limit - usage.used, 0)
        }
        return max(dailyRequestLimit - dailyRequestCount, 0)
    }

    func recordRequestStarted() {
        rollDailyCounterIfNeeded()
        dailyRequestCount += 1
        defaults.set(dailyRequestCount, forKey: SettingsKeys.dailyRequestCount)
        lastRequestAt = Date()
    }

    func record(usage: TokenUsage, rateLimit: RateLimitInfo?) {
        sessionRequests += 1
        sessionPromptTokens += usage.promptTokens
        sessionCompletionTokens += usage.completionTokens
        if let rateLimit, rateLimit.limit != nil || rateLimit.remaining != nil {
            lastRateLimit = rateLimit
            let used = rateLimit.limit.map { max($0 - (rateLimit.remaining ?? $0), 0) }
            if let limit = rateLimit.limit, let used {
                // Keep spending/rate-limit details from the last /key probe:
                // header info only updates the request counter.
                var merged = lastFreeTierUsage ?? FreeTierUsage(used: used, limit: limit)
                merged.used = used
                merged.limit = limit
                merged.remaining = rateLimit.remaining
                lastFreeTierUsage = merged
                defaults.set(limit, forKey: SettingsKeys.lastFreeLimit)
                defaults.set(used, forKey: SettingsKeys.lastFreeUsed)
            }
        }
    }

    func record(freeTier usage: FreeTierUsage) {
        lastFreeTierUsage = usage
        freeTierProbeMessage = nil
        defaults.set(usage.limit, forKey: SettingsKeys.lastFreeLimit)
        defaults.set(usage.used, forKey: SettingsKeys.lastFreeUsed)
        if let data = try? JSONEncoder().encode(usage) {
            defaults.set(data, forKey: SettingsKeys.lastFreeUsage)
        }
    }

    func record(rateLimit: RateLimitInfo) {
        guard rateLimit.limit != nil || rateLimit.remaining != nil else { return }
        lastRateLimit = rateLimit
    }

    func record(freeTierProbeFailure message: String) {
        freeTierProbeMessage = message
    }
}

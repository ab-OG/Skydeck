import Foundation

/// Static catalogue of provider endpoints shown in Settings.
enum ProviderCatalog {
    static let openRouterBaseURL = "https://openrouter.ai/api/v1"
    static let openRouterChatEndpoint = URL(string: "https://openrouter.ai/api/v1/chat/completions")!
    static let openRouterKeyEndpoint = URL(string: "https://openrouter.ai/api/v1/key")!
    static let openRouterHost = "openrouter.ai"
    static let defaultFreeDailyAllowance = 50
    static let highFreeDailyAllowance = 1000
}

enum PresetTier: String, Sendable {
    case free
    case paid
    case custom
}

/// A menu-bar model choice. Model IDs were verified against the live
/// `https://openrouter.ai/api/v1/models` catalogue.
struct ModelPreset: Identifiable, Sendable, Hashable {
    let id: String
    let name: String
    let modelID: String
    let tagline: String
    let badge: String?
    let tier: PresetTier
    let contextLabel: String?

    static let nemotronFree = ModelPreset(
        id: "nemotron-free",
        name: "Nemotron 3.5 Super VL",
        modelID: "nvidia/nemotron-3.5-super-vl:free",
        tagline: "Free vision + tools",
        badge: "FREE",
        tier: .free,
        contextLabel: "1M ctx"
    )

    static let gemmaFree = ModelPreset(
        id: "gemma-free",
        name: "Gemma 4 31B",
        modelID: "google/gemma-4-31b-it:free",
        tagline: "Free vision + tools",
        badge: "FREE",
        tier: .free,
        contextLabel: "262K ctx"
    )

    static let routerFree = ModelPreset(
        id: "router-free",
        name: "OpenRouter Free Router",
        modelID: "openrouter/free",
        tagline: "Auto-picks a free vision model",
        badge: "FREE",
        tier: .free,
        contextLabel: "200K ctx"
    )

    static let deepSeekFlash = ModelPreset(
        id: "deepseek-flash",
        name: "DeepSeek V4.1 Flash",
        modelID: "deepseek/deepseek-v4.1-flash",
        tagline: "Fast & cheap · $0.05 in / $0.48 out per M",
        badge: "FAST",
        tier: .paid,
        contextLabel: "1M ctx"
    )

    static let custom = ModelPreset(
        id: "custom",
        name: "Custom OpenAI-compatible",
        modelID: "",
        tagline: "Any provider, your base URL and model ID",
        badge: "CUSTOM",
        tier: .custom,
        contextLabel: nil
    )

    static let all: [ModelPreset] = [
        .nemotronFree, .gemmaFree, .routerFree, .deepSeekFlash, .custom
    ]

    static func preset(id: String) -> ModelPreset {
        all.first(where: { $0.id == id }) ?? .nemotronFree
    }
}

enum CursorMotion: String, CaseIterable, Sendable, Identifiable {
    case smooth
    case instant

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smooth: return "Smooth"
        case .instant: return "Instant"
        }
    }
}

/// Extra OpenAI-compatible providers the agent can fall back to when the
/// primary one is rate-limited, out of credits or down.
enum FallbackProvider: String, Codable, CaseIterable, Sendable, Identifiable {
    case gemini
    case mistral

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gemini: return "Google Gemini"
        case .mistral: return "Mistral"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/openai"
        case .mistral: return "https://api.mistral.ai/v1"
        }
    }

    /// Vision + tool-calling models. Editable in Settings because providers
    /// rename models often.
    var defaultModelID: String {
        switch self {
        case .gemini: return "gemini-2.5-flash"
        case .mistral: return "pixtral-large-latest"
        }
    }

    var credentialAccount: String { "provider.\(rawValue).apiKey" }
}

/// User-editable fallback entry. The key itself lives in the credential file,
/// never in UserDefaults.
struct FallbackProviderConfig: Codable, Sendable, Equatable, Identifiable {
    var provider: FallbackProvider
    var enabled: Bool
    var modelID: String

    var id: FallbackProvider { provider }

    static let defaults: [FallbackProviderConfig] = FallbackProvider.allCases.map {
        FallbackProviderConfig(provider: $0, enabled: true, modelID: $0.defaultModelID)
    }
}

struct CaptureConfiguration: Sendable, Equatable {
    var maxImageWidth: Int
    var jpegQuality: Double
    var framesPerSecond: Double
    var changeThreshold: Double

    static let `default` = CaptureConfiguration(
        maxImageWidth: 1024,
        jpegQuality: 0.55,
        framesPerSecond: 1.0,
        changeThreshold: 0.015
    )
}

/// A lightweight record shown in the Activity timeline.
struct TimelineEntry: Identifiable, Sendable, Equatable {
    enum Kind: String, Sendable {
        case goal
        case steer
        case thought
        case action
        case approval
        case success
        case error
        case info
    }

    let id: UUID
    let kind: Kind
    let title: String
    let detail: String?
    let timestamp: Date

    init(
        id: UUID = UUID(),
        kind: Kind,
        title: String,
        detail: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.timestamp = timestamp
    }
}

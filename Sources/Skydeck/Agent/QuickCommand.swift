import AppKit
import Foundation

/// Deterministic, no-model shortcuts for the commands people say most:
/// "open WhatsApp", "open Chrome and search for tacos", "Skydeck, stop".
/// They work even when the network is down, without an API key and without
/// waking the vision model, which is exactly what makes hands-free mode feel
/// instant.
enum QuickCommand: Equatable, Sendable {
    case openApp(String)
    case openURL(String)
    case search(String)
    case stop
}

struct QuickPlan: Equatable, Sendable {
    var steps: [QuickCommand]
    /// Anything after the local steps (e.g. "open Chrome and book a flight"):
    /// the app is opened first, then the rest goes to the vision agent.
    var remainder: String?
}

enum QuickCommandParser {
    private static let wakePrefixes = [
        "hey skydeck", "hey sky deck", "hey skydive", "hey sky dive",
        "okay skydeck", "ok skydeck",
        "skydeck", "sky deck", "skydive", "sky dive", "sky desk", "skytech", "sky tech"
    ]

    /// Removes a leading "Skydeck / Hey Skydeck / OK Skydeck" wake word.
    static func stripWakeWord(_ raw: String) -> (text: String, hadWakeWord: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        for prefix in wakePrefixes {
            guard lower.hasPrefix(prefix) else { continue }
            let afterIndex = lower.index(lower.startIndex, offsetBy: prefix.count)
            if afterIndex < lower.endIndex {
                let next = lower[afterIndex]
                if next.isLetter || next.isNumber { continue }
            }
            let rest = String(trimmed.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.:;-")))
            return (rest, true)
        }
        return (trimmed, false)
    }

    static func isStop(_ raw: String) -> Bool {
        let phrase = stripWakeWord(raw).text
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return [
            "stop", "stop it", "stop now", "cancel", "cancel that", "abort",
            "never mind", "nevermind", "stop skydeck", "skydeck stop",
            "stop the agent", "abort the task"
        ].contains(phrase)
    }

    /// Verbs that usually begin an instruction to the computer. Used only for
    /// hands-free background listening so people can say "open WhatsApp" or
    /// "reply to mom" without a wake word, while ambient chatter
    /// ("I'm hungry", "what time is it", "thanks") is ignored.
    ///
    /// Deliberately imperative-only: question words and weak verbs ("what",
    /// "how", "check", "read", "tell", "make", "take"…) are excluded because
    /// they are far more often conversation than a command, and a false
    /// positive starts an autonomous run.
    private static let commandOpeners: Set<String> = [
        "open", "launch", "start", "switch", "bring", "show", "go", "navigate", "visit",
        "search", "google", "look", "lookup", "find", "click", "tap", "select", "choose",
        "type", "write", "enter", "fill", "press", "scroll", "drag",
        "submit", "send", "reply", "respond", "forward", "delete", "remove", "close",
        "quit", "play", "pause", "resume", "stop", "mute", "unmute", "turn", "set", "change",
        "create", "add", "book", "buy", "order", "download", "install", "upload",
        "copy", "paste", "cut", "save", "rename", "share", "call", "text", "message", "email",
        "summarize", "translate", "convert", "schedule", "remind",
        "zoom", "refresh", "reload", "like", "comment", "follow", "post", "tweet",
        "record", "screenshot", "login", "log"
    ]

    /// True when a sentence spoken in the background sounds like an
    /// instruction rather than ambient conversation. Questions never do.
    static func looksLikeCommand(_ raw: String) -> Bool {
        let text = stripWakeWord(raw).text
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !text.isEmpty else { return false }
        let lower = text.lowercased()
        if isStop(lower) { return true }
        // A question is conversation, even when it starts with a verb.
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?") { return false }
        let words = lower
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",")))
            .filter { !$0.isEmpty }
        guard words.count >= 2 else { return false }

        // Polite lead-ins only count when an imperative verb follows:
        // "can you open Chrome" is a command, "can you believe this" is not.
        var rest = lower
        for prefix in politePrefixes where rest.hasPrefix(prefix) {
            rest = String(rest.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            let next = rest.split(separator: " ").first
                .map { String($0).trimmingCharacters(in: .punctuationCharacters) } ?? ""
            return commandOpeners.contains(next)
        }

        let first = words[0].trimmingCharacters(in: CharacterSet.punctuationCharacters)
        return commandOpeners.contains(first)
    }

    private static let politePrefixes = [
        "can you", "could you", "would you", "will you", "please", "help me",
        "i want you to", "i need you to", "i'd like you to"
    ]

    /// Parses a local plan. Returns nil when the request needs the vision agent.
    static func parse(_ raw: String) -> QuickPlan? {
        let cleaned = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !cleaned.isEmpty else { return nil }
        if isStop(cleaned) {
            return QuickPlan(steps: [.stop], remainder: nil)
        }

        // Only "open/launch/..." commands are split into [local step] + rest.
        // A search query may legitimately contain "and", so it is never split.
        if startsWithOpenVerb(cleaned),
           let split = splitFirstCompound(cleaned) {
            let first = cleaned.prefix(split.firstLength).trimmingCharacters(in: .whitespaces)
            let rest = cleaned.dropFirst(split.firstLength + split.separatorLength)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            if let firstCommand = parseSingle(first) {
                if rest.isEmpty {
                    return QuickPlan(steps: [firstCommand], remainder: nil)
                }
                if let secondCommand = parseSingle(rest) {
                    return QuickPlan(steps: [firstCommand, secondCommand], remainder: nil)
                }
                return QuickPlan(steps: [firstCommand], remainder: rest)
            }
            return nil
        }

        if let single = parseSingle(cleaned) {
            return QuickPlan(steps: [single], remainder: nil)
        }
        return nil
    }

    // MARK: Single commands

    private static let searchPrefixes = [
        "search the web for ", "search the web ", "search google for ",
        "search on google for ", "web search for ", "web search ",
        "search for ", "search ", "google for ", "google ",
        "look up ", "lookup "
    ]

    private static let openPrefixes = [
        "open up ", "open ", "launch ", "start ", "switch to ",
        "bring up ", "show me ", "go to ", "take me to ",
        "navigate to ", "visit "
    ]

    private static func parseSingle(_ raw: String) -> QuickCommand? {
        let text = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !text.isEmpty else { return nil }
        let lower = text.lowercased()

        for prefix in searchPrefixes where lower.hasPrefix(prefix) {
            var query = String(text.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            for filler in ["the web", "web", "google", "for", "the", "a", "an", "of"] {
                if query.lowercased() == filler { query = "" }
            }
            guard !query.isEmpty else { return nil }
            return .search(query)
        }

        for prefix in openPrefixes where lower.hasPrefix(prefix) {
            var target = String(text.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            guard !target.isEmpty else { return nil }
            if target.lowercased().hasPrefix("the ") { target = String(target.dropFirst(4)) }
            if looksLikeURL(target) {
                return .openURL(normalizedURLString(target))
            }
            return .openApp(target)
        }

        // A bare domain typed as a command ("youtube.com").
        if looksLikeURL(text), text.contains(".") {
            return .openURL(normalizedURLString(text))
        }
        return nil
    }

    // MARK: Helpers

    private static func startsWithOpenVerb(_ text: String) -> Bool {
        let lower = text.lowercased()
        let verbs = ["open ", "open up ", "launch ", "start ", "switch to ", "bring up ", "show me "]
        return verbs.contains { lower.hasPrefix($0) }
    }

    /// Finds the first " and " / " then " / " and then " / ", " separator and
    /// returns its position so the caller can keep the rest (including further
    /// "and"s) intact for search queries. A comma is included because speech
    /// recognition often renders a spoken pause as "open WhatsApp, text Alex".
    private static func splitFirstCompound(_ text: String) -> (firstLength: Int, separatorLength: Int)? {
        let lower = text.lowercased()
        let separators = [" and then ", " then ", " and ", ", "]
        var best: (Int, Int)?
        for separator in separators {
            if let range = lower.range(of: separator) {
                let start = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if best == nil || start < best!.0 {
                    best = (start, separator.count)
                }
            }
        }
        return best.map { ($0.0, $0.1) }
    }

    static func looksLikeURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") {
            return true
        }
        if lower.contains("://") { return true }
        // host.tld or host.tld/path, no spaces
        guard !text.contains(" ") else { return false }
        let pattern = #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+(:\d+)?(/[^\s]*)?$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    static func normalizedURLString(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*://"#, options: .regularExpression) != nil {
            return trimmed
        }
        return "https://" + trimmed
    }
}

// MARK: - Launching apps and URLs

@MainActor
enum AppLauncher {
    struct AppMatch: Sendable, Equatable {
        var url: URL
        var name: String
        var bundleID: String?
    }

    enum LaunchError: Error, LocalizedError, Sendable {
        case appNotFound(String)
        case invalidURL(String)
        case openFailed(String)
        case closeFailed(String)

        var errorDescription: String? {
            switch self {
            case .appNotFound(let name):
                return "I couldn't find an app called “\(name)”."
            case .invalidURL(let value):
                return "“\(value)” is not a valid web address."
            case .openFailed(let target):
                return "macOS refused to open “\(target)”."
            case .closeFailed(let message):
                return message
            }
        }
    }

    private static var cachedApps: [AppMatch]?

    private static let aliases: [String: String] = [
        "chrome": "com.google.Chrome",
        "google chrome": "com.google.Chrome",
        "safari": "com.apple.Safari",
        "firefox": "org.mozilla.firefox",
        "brave": "com.brave.Browser",
        "brave browser": "com.brave.Browser",
        "mail": "com.apple.mail",
        "email": "com.apple.mail",
        "apple mail": "com.apple.mail",
        "messages": "com.apple.MobileSMS",
        "imessage": "com.apple.MobileSMS",
        "whatsapp": "net.whatsapp.WhatsApp",
        "telegram": "ru.keepcoder.Telegram",
        "slack": "com.tinyspeck.slackmacgap",
        "signal": "org.whispersystems.signal-desktop",
        "spotify": "com.spotify.client",
        "music": "com.apple.Music",
        "settings": "com.apple.systempreferences",
        "system settings": "com.apple.systempreferences",
        "system preferences": "com.apple.systempreferences",
        "preferences": "com.apple.systempreferences",
        "finder": "com.apple.finder",
        "terminal": "com.apple.Terminal",
        "notes": "com.apple.Notes",
        "reminders": "com.apple.reminders",
        "calendar": "com.apple.iCal",
        "photos": "com.apple.Photos",
        "calculator": "com.apple.calculator",
        "app store": "com.apple.AppStore",
        "activity monitor": "com.apple.ActivityMonitor",
        "preview": "com.apple.Preview",
        "textedit": "com.apple.TextEdit",
        "facetime": "com.apple.FaceTime",
        "maps": "com.apple.Maps",
        "keynote": "com.apple.iWork.Keynote",
        "numbers": "com.apple.iWork.Numbers",
        "pages": "com.apple.iWork.Pages",
        "xcode": "com.apple.dt.Xcode",
        "vs code": "com.microsoft.VSCode",
        "visual studio code": "com.microsoft.VSCode",
        "vscode": "com.microsoft.VSCode",
        "github desktop": "com.github.GitHubClient",
        "zoom": "us.zoom.xos",
        "quicktime player": "com.apple.QuickTimePlayerX"
    ]

    private static let knownSites: [String: String] = [
        "youtube": "https://www.youtube.com",
        "gmail": "https://mail.google.com",
        "gmail.com": "https://mail.google.com",
        "google mail": "https://mail.google.com",
        "google": "https://www.google.com",
        "google maps": "https://maps.google.com",
        "google drive": "https://drive.google.com",
        "drive": "https://drive.google.com",
        "google docs": "https://docs.google.com",
        "docs": "https://docs.google.com",
        "google calendar": "https://calendar.google.com",
        "twitter": "https://x.com",
        "x": "https://x.com",
        "x.com": "https://x.com",
        "instagram": "https://www.instagram.com",
        "facebook": "https://www.facebook.com",
        "linkedin": "https://www.linkedin.com",
        "reddit": "https://www.reddit.com",
        "github": "https://github.com",
        "netflix": "https://www.netflix.com",
        "amazon": "https://www.amazon.com",
        "flipkart": "https://www.flipkart.com",
        "whatsapp web": "https://web.whatsapp.com",
        "web whatsapp": "https://web.whatsapp.com",
        "whatsapp": "https://web.whatsapp.com",
        "chatgpt": "https://chatgpt.com",
        "chat gpt": "https://chatgpt.com",
        "openai": "https://chatgpt.com",
        "claude": "https://claude.ai",
        "gemini": "https://gemini.google.com",
        "openrouter": "https://openrouter.ai",
        "notion": "https://www.notion.so",
        "spotify web": "https://open.spotify.com",
        "openrouter.ai": "https://openrouter.ai"
    ]

    // MARK: Resolution

    static func resolveApp(named raw: String) -> AppMatch? {
        let query = cleanAppName(raw)
        guard !query.isEmpty else { return nil }
        let normalizedQuery = normalize(query)

        // 1. Known aliases (bundle identifiers survive renames).
        if let bundleID = aliases[query.lowercased()],
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let bundle = Bundle(url: url)
            let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                ?? query
            return AppMatch(url: url, name: name, bundleID: bundleID)
        }

        // 2. Installed app bundles: exact, then word-boundary, then suffix.
        let apps = installedApps()
        let candidates: [(AppMatch, Int)] = apps.compactMap { app in
            let normalizedName = normalize(app.name)
            if normalizedName == normalizedQuery { return (app, 0) }
            let words = app.name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            let queryWords = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            if !queryWords.isEmpty, queryWords.allSatisfy({ q in words.contains(where: { $0 == q || normalize($0) == normalize(q) }) }) {
                return (app, 1)
            }
            if normalizedQuery.count >= 3, normalizedName.hasSuffix(normalizedQuery) {
                return (app, 2)
            }
            return nil
        }
        if let best = candidates.sorted(by: {
            if $0.1 != $1.1 { return $0.1 < $1.1 }
            return $0.0.name.count < $1.0.name.count
        }).first {
            return best.0
        }

        // 3. LaunchServices bundle lookup by exact display name.
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: query) {
            return AppMatch(url: url, name: query, bundleID: query)
        }
        return nil
    }

    static func knownSiteURL(for raw: String) -> URL? {
        let query = cleanAppName(raw).lowercased()
        if let site = knownSites[query] {
            return URL(string: site)
        }
        // "youtube.com" / "www.youtube.com"
        let stripped = query
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let site = knownSites[stripped] {
            return URL(string: site)
        }
        return nil
    }

    /// True when a local quick step can run without the vision agent.
    static func canResolve(_ command: QuickCommand) -> Bool {
        switch command {
        case .openApp(let name):
            return resolveApp(named: name) != nil || knownSiteURL(for: name) != nil
        case .openURL, .search, .stop:
            return true
        }
    }

    // MARK: Actions

    /// Opens (or activates) an app. Falls back to a known website, then to
    /// LaunchServices' `open -a`, so "open WhatsApp" works regardless of where
    /// the app lives.
    @discardableResult
    static func openApp(named raw: String) async throws -> String {
        let name = cleanAppName(raw)
        guard !name.isEmpty else { throw LaunchError.appNotFound(raw) }

        if let app = resolveApp(named: name) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: app.url, configuration: configuration, completionHandler: nil)
            // Poll instead of sleeping a fixed amount: return the moment the
            // app is frontmost so the follow-up command can start sooner.
            await waitUntilFrontmost(bundleID: app.bundleID, name: app.name, timeout: 1.5)
            return app.name
        }
        if let site = knownSiteURL(for: name) {
            let opened = try openURL(site.absoluteString)
            return opened
        }
        if let launched = launchWithOpenCommand(name) {
            return launched
        }
        throw LaunchError.appNotFound(name)
    }

    /// Quits ONE named running app gracefully (the app may show its own save
    /// dialog). Never closes Skydeck itself. Returns a plain-language result.
    @discardableResult
    static func closeApp(named raw: String) async throws -> String {
        let name = cleanAppName(raw)
        guard !name.isEmpty else { throw LaunchError.appNotFound(raw) }
        let query = name.lowercased()
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
        }
        let match: NSRunningApplication?
        if let bundleID = aliases[query] {
            match = running.first { $0.bundleIdentifier == bundleID }
        } else {
            match = running.first { ($0.localizedName ?? "").lowercased() == query }
                ?? running.first { ($0.localizedName ?? "").lowercased().hasPrefix(query) }
                ?? running.first { ($0.localizedName ?? "").lowercased().contains(query) }
        }
        guard let app = match else { return "\(name) is not running." }
        guard app.bundleIdentifier != Bundle.main.bundleIdentifier else {
            throw LaunchError.closeFailed("Skydeck cannot close itself.")
        }
        let label = app.localizedName ?? name
        guard app.terminate() else {
            throw LaunchError.closeFailed("macOS refused to close \(label); it may be busy or showing a dialog.")
        }
        let deadline = Date().addingTimeInterval(3)
        while !app.isTerminated && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(80))
        }
        if app.isTerminated {
            return "Closed \(label)."
        }
        return "Asked \(label) to quit; it is still shutting down (it may be showing a save dialog)."
    }

    @discardableResult
    static func openURL(_ raw: String) throws -> String {        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LaunchError.invalidURL(raw) }
        let string = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "mailto", "tel"].contains(scheme),
              url.host != nil || scheme == "mailto" || scheme == "tel" else {
            throw LaunchError.invalidURL(raw)
        }
        guard NSWorkspace.shared.open(url) else {
            throw LaunchError.openFailed(string)
        }
        return url.absoluteString
    }

    @discardableResult
    static func searchWeb(_ query: String) throws -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LaunchError.invalidURL("empty search") }
        var components = URLComponents(string: "https://www.google.com/search")
        components?.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        guard let url = components?.url, NSWorkspace.shared.open(url) else {
            throw LaunchError.openFailed(trimmed)
        }
        return url.absoluteString
    }

    // MARK: Helpers

    /// Waits (briefly) until the launched app is frontmost. Returns as soon as
    /// it is, so a fast app costs almost nothing and a slow one gets up to
    /// `timeout` seconds before the next step runs anyway.
    private static func waitUntilFrontmost(bundleID: String?, name: String, timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let front = NSWorkspace.shared.frontmostApplication {
                let bundleMatches = bundleID != nil && front.bundleIdentifier == bundleID
                let nameMatches = front.localizedName?.caseInsensitiveCompare(name) == .orderedSame
                if bundleMatches || nameMatches { return }
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private static func launchWithOpenCommand(_ name: String) -> String? {
        guard !name.hasPrefix("-"), !name.contains("/") else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", name]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? name : nil
        } catch {
            return nil
        }
    }

    private static func installedApps() -> [AppMatch] {
        if let cachedApps { return cachedApps }
        let directories = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/Applications/Utilities",
            NSHomeDirectory() + "/Applications"
        ]
        var result: [AppMatch] = []
        var seen = Set<String>()
        let manager = FileManager.default
        for directory in directories {
            let url = URL(fileURLWithPath: directory)
            guard let items = try? manager.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items where item.pathExtension.lowercased() == "app" {
                let key = item.standardizedFileURL.path
                guard seen.insert(key).inserted else { continue }
                let bundle = Bundle(url: item)
                let displayName = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? item.deletingPathExtension().lastPathComponent
                result.append(AppMatch(url: item, name: displayName, bundleID: bundle?.bundleIdentifier))
            }
        }
        cachedApps = result
        return result
    }

    private static func cleanAppName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = name.lowercased()
        if lower.hasPrefix("the ") { name = String(name.dropFirst(4)) }
        if lower.hasPrefix("my ") { name = String(name.dropFirst(3)) }
        for suffix in [" application", " app", ".app"] where name.lowercased().hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalize(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }
}

import Foundation
import Testing
@testable import Skydeck

@Suite("Quick commands")
struct QuickCommandTests {
    // MARK: Wake word

    @Test func stripsWakeWords() {
        let a = QuickCommandParser.stripWakeWord("Skydeck, open WhatsApp")
        #expect(a.hadWakeWord)
        #expect(a.text == "open WhatsApp")

        let b = QuickCommandParser.stripWakeWord("Hey Skydeck, open WhatsApp")
        #expect(b.hadWakeWord)
        #expect(b.text == "open WhatsApp")

        let c = QuickCommandParser.stripWakeWord("OK Skydeck search for tacos")
        #expect(c.hadWakeWord)
        #expect(c.text == "search for tacos")

        let bare = QuickCommandParser.stripWakeWord("Skydeck")
        #expect(bare.hadWakeWord)
        #expect(bare.text == "")

        let plain = QuickCommandParser.stripWakeWord("open WhatsApp")
        #expect(!plain.hadWakeWord)
        #expect(plain.text == "open WhatsApp")

        // Common speech-recognition spellings of the wake word.
        for misheard in ["Skydive, open WhatsApp", "Sky dive open WhatsApp", "Sky desk, open WhatsApp"] {
            let result = QuickCommandParser.stripWakeWord(misheard)
            #expect(result.hadWakeWord, "\(misheard) should be heard as the wake word")
            #expect(result.text == "open WhatsApp")
        }
    }

    @Test func recognisesStopPhrases() {
        for phrase in ["stop", "Skydeck, stop", "cancel that", "never mind", "abort the task"] {
            #expect(QuickCommandParser.isStop(phrase), "\(phrase) should stop")
        }
        #expect(!QuickCommandParser.isStop("open WhatsApp"))
        #expect(QuickCommandParser.parse("stop") == QuickPlan(steps: [.stop], remainder: nil))
    }

    @Test func recognisesInstructionsWithoutWakeWord() {
        for phrase in [
            "open WhatsApp", "Open the Settings app", "go to youtube.com", "search for tacos",
            "click on the send button", "reply to mom on WhatsApp", "send a message to Sam",
            "type hello into the box", "scroll down", "play some jazz on Spotify",
            "can you open Chrome", "could you find a flight to Paris",
            "please turn down the volume", "remind me to call the dentist"
        ] {
            #expect(QuickCommandParser.looksLikeCommand(phrase), "\(phrase) should count as a command")
        }
        for phrase in [
            "I'm hungry", "that was funny", "okay", "thanks", "hmm", "so anyway",
            "yes", "no", "wait", "what's the weather in Paris", "can you believe this"
        ] {
            #expect(!QuickCommandParser.looksLikeCommand(phrase), "\(phrase) should be ignored as chatter")
        }
        // Still a command when the wake word is attached.
        #expect(QuickCommandParser.looksLikeCommand("Skydeck, open WhatsApp"))
    }

    // MARK: Open

    @Test func opensAppsByTheNamesPeopleSay() {
        #expect(QuickCommandParser.parse("open WhatsApp") == QuickPlan(steps: [.openApp("WhatsApp")], remainder: nil))
        #expect(QuickCommandParser.parse("Open whatsapp.") == QuickPlan(steps: [.openApp("whatsapp")], remainder: nil))
        #expect(QuickCommandParser.parse("launch Google Chrome") == QuickPlan(steps: [.openApp("Google Chrome")], remainder: nil))
        #expect(QuickCommandParser.parse("switch to Spotify") == QuickPlan(steps: [.openApp("Spotify")], remainder: nil))
        #expect(QuickCommandParser.parse("show me the Notes app") == QuickPlan(steps: [.openApp("Notes app")], remainder: nil))
    }

    @Test func opensURLsAndKnownSites() {
        #expect(QuickCommandParser.parse("open youtube.com") == QuickPlan(steps: [.openURL("https://youtube.com")], remainder: nil))
        #expect(QuickCommandParser.parse("go to https://example.com/a?b=1") == QuickPlan(steps: [.openURL("https://example.com/a?b=1")], remainder: nil))
        #expect(QuickCommandParser.parse("www.google.com") == QuickPlan(steps: [.openURL("https://www.google.com")], remainder: nil))
        #expect(QuickCommandParser.parse("visit httpx://bad") == QuickPlan(steps: [.openURL("httpx://bad")], remainder: nil))
    }

    // MARK: Search

    @Test func searchesWithoutSplittingOnAnd() {
        #expect(QuickCommandParser.parse("search for mac and cheese") == QuickPlan(steps: [.search("mac and cheese")], remainder: nil))
        #expect(QuickCommandParser.parse("google best coffee near me") == QuickPlan(steps: [.search("best coffee near me")], remainder: nil))
        #expect(QuickCommandParser.parse("look up openrouter") == QuickPlan(steps: [.search("openrouter")], remainder: nil))
        #expect(QuickCommandParser.parse("search for cats and dogs then feed them") == QuickPlan(steps: [.search("cats and dogs then feed them")], remainder: nil))
    }

    @Test func incompleteSearchPhraseIsNotASearch() {
        // "search for" alone must not search Google for the word "for".
        #expect(QuickCommandParser.parse("search for") == nil)
        #expect(QuickCommandParser.parse("search the web") == nil)
        #expect(QuickCommandParser.parse("google") == nil)
        #expect(QuickCommandParser.parse("look up") == nil)
    }

    @Test func backgroundFilterIgnoresQuestionsAndChatter() {
        #expect(QuickCommandParser.looksLikeCommand("open Safari"))
        #expect(QuickCommandParser.looksLikeCommand("send this to Alex"))
        #expect(QuickCommandParser.looksLikeCommand("text mom I'll be late"))
        #expect(!QuickCommandParser.looksLikeCommand("what time is it"))
        #expect(!QuickCommandParser.looksLikeCommand("how do I open this"))
        #expect(!QuickCommandParser.looksLikeCommand("is it going to rain?"))
        #expect(!QuickCommandParser.looksLikeCommand("I think we should go now"))
        #expect(!QuickCommandParser.looksLikeCommand("check this out"))
        #expect(!QuickCommandParser.looksLikeCommand("thanks"))
        #expect(!QuickCommandParser.looksLikeCommand("please pass the salt"))
    }

    // MARK: Compound

    @Test func compoundOpenThenLocalSecondStep() {
        #expect(
            QuickCommandParser.parse("open Chrome and search for tacos")
                == QuickPlan(steps: [.openApp("Chrome"), .search("tacos")], remainder: nil)
        )
        #expect(
            QuickCommandParser.parse("open WhatsApp and then open Spotify")
                == QuickPlan(steps: [.openApp("WhatsApp"), .openApp("Spotify")], remainder: nil)
        )
    }

    @Test func compoundOpenThenAgentRemainder() {
        #expect(
            QuickCommandParser.parse("open Chrome and book a flight to Paris")
                == QuickPlan(steps: [.openApp("Chrome")], remainder: "book a flight to Paris")
        )
        #expect(
            QuickCommandParser.parse("open WhatsApp then send mom a message")
                == QuickPlan(steps: [.openApp("WhatsApp")], remainder: "send mom a message")
        )
        // Speech recognition often renders the pause as a comma.
        #expect(
            QuickCommandParser.parse("Open WhatsApp, text Alex")
                == QuickPlan(steps: [.openApp("WhatsApp")], remainder: "text Alex")
        )
        #expect(
            QuickCommandParser.parse("open Notes, write down milk and eggs")
                == QuickPlan(steps: [.openApp("Notes")], remainder: "write down milk and eggs")
        )
    }

    // MARK: Not local

    @Test func leavesGeneralRequestsToTheModel() {
        #expect(QuickCommandParser.parse("what time is it in Tokyo") == nil)
        #expect(QuickCommandParser.parse("type hello into the box") == nil)
        #expect(QuickCommandParser.parse("reply to the last email from Sam") == nil)
        #expect(QuickCommandParser.parse("") == nil)
        #expect(QuickCommandParser.parse("   ") == nil)
    }

    // MARK: App resolution

    @Test @MainActor func resolvesInstalledAppsAndAliases() {
        #expect(AppLauncher.resolveApp(named: "WhatsApp")?.bundleID == "net.whatsapp.WhatsApp")
        #expect(AppLauncher.resolveApp(named: "the WhatsApp app")?.bundleID == "net.whatsapp.WhatsApp")
        #expect(AppLauncher.resolveApp(named: "Chrome")?.bundleID == "com.google.Chrome")
        #expect(AppLauncher.resolveApp(named: "Google Chrome")?.bundleID == "com.google.Chrome")
        #expect(AppLauncher.resolveApp(named: "Safari")?.bundleID == "com.apple.Safari")
        #expect(AppLauncher.resolveApp(named: "NoSuchAppAnywhere") == nil)
    }

    @Test @MainActor func resolvesKnownSitesAndCapabilities() {
        #expect(AppLauncher.knownSiteURL(for: "youtube")?.absoluteString == "https://www.youtube.com")
        #expect(AppLauncher.knownSiteURL(for: "www.gmail.com")?.absoluteString == "https://mail.google.com")
        #expect(AppLauncher.knownSiteURL(for: "not a site") == nil)

        #expect(AppLauncher.canResolve(.openApp("WhatsApp")))
        #expect(AppLauncher.canResolve(.openApp("youtube")))
        #expect(!AppLauncher.canResolve(.openApp("NoSuchAppAnywhere")))
        #expect(AppLauncher.canResolve(.openURL("https://example.com")))
        #expect(AppLauncher.canResolve(.search("anything")))
        #expect(AppLauncher.canResolve(.stop))
    }
}

@Suite("Native open tools")
struct NativeOpenToolTests {
    @Test func parsesOpenApp() throws {
        let action = try AgentAction.parse(toolName: "open_app", argumentsJSON: #"{"name":"WhatsApp"}"#)
        #expect(action == .openApp(name: "WhatsApp"))
        #expect(action.toolName == "open_app")
        #expect(action.summary == "Open app: WhatsApp")

        let alias = try AgentAction.parse(toolName: "open_app", argumentsJSON: #"{"app":"Google Chrome"}"#)
        #expect(alias == .openApp(name: "Google Chrome"))

        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "open_app", argumentsJSON: "{}")
        }
    }

    @Test func parsesCloseApp() throws {
        let action = try AgentAction.parse(toolName: "close_app", argumentsJSON: #"{"name":"Notes"}"#)
        #expect(action == .closeApp(name: "Notes"))
        #expect(action.toolName == "close_app")
        #expect(action.summary == "Close app: Notes")
        #expect(ToolCatalog.tools.contains(where: { $0.function.name == "close_app" }))
        #expect(ToolCatalog.systemPrompt.contains("close_app"))
    }

    @Test func parsesOpenURLAndSearch() throws {
        let open = try AgentAction.parse(toolName: "open_url", argumentsJSON: #"{"url":"https://example.com"}"#)
        #expect(open == .openURL(url: "https://example.com"))
        #expect(open.toolName == "open_url")
        #expect(open.summary == "Open URL: https://example.com")

        let search = try AgentAction.parse(toolName: "search_web", argumentsJSON: #"{"query":"tacos near me"}"#)
        #expect(search == .searchWeb(query: "tacos near me"))
        #expect(search.toolName == "search_web")
        #expect(search.summary == "Search the web: tacos near me")

        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "open_url", argumentsJSON: "{}")
        }
        #expect(throws: AgentActionError.self) {
            try AgentAction.parse(toolName: "search_web", argumentsJSON: #"{"query":"  "}"#)
        }
    }

    @Test func toolCatalogAdvertisesNativeTools() {
        let names = Set(ToolCatalog.tools.map(\.function.name))
        #expect(names.contains("open_app"))
        #expect(names.contains("open_url"))
        #expect(names.contains("search_web"))
        #expect(names.contains("click"))
        #expect(names.contains("finish"))
        #expect(ToolCatalog.systemPrompt.contains("open_app"))
        #expect(ToolCatalog.systemPrompt.contains("open_url"))
    }

    @Test func nativeToolsNeverNeedApproval() {
        for action in [AgentAction.openApp(name: "WhatsApp"), .openURL(url: "https://example.com"), .searchWeb(query: "cats")] {
            let decision = SafetyPolicy.decision(
                for: action,
                snapshot: nil,
                confirmDestructive: true,
                requireShellApproval: true
            )
            #expect(decision == .allow)
        }
    }

    @Test @MainActor func voicePreferencesDefaultOnAndPersist() {
        let suite = "skydeck.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SettingsStore(defaults: defaults)
        #expect(store.alwaysListen)
        #expect(store.requireWakeWord)
        #expect(store.preferOnDevice)

        store.alwaysListen = false
        store.requireWakeWord = false
        store.preferOnDevice = false
        let reloaded = SettingsStore(defaults: defaults)
        #expect(!reloaded.alwaysListen)
        #expect(!reloaded.requireWakeWord)
        #expect(!reloaded.preferOnDevice)
    }
}

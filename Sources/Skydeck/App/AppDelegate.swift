import AppKit
import AVFoundation
import CoreGraphics
import Speech
import SwiftUI

/// AppKit lifecycle ownership: creates the long-lived state and the
/// command-bar controller exactly once, then hands control to SwiftUI.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState()
    private var commandBar: CommandBarController?
    private var settingsWindow: NSWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // LSUIElement apps have no Dock tile, but Finder, About and alerts
        // still use the app icon. Set it explicitly from the bundled .icns.
        if let iconURL = Bundle.main.url(forResource: "Skydeck", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = icon
        }

        // Keep the "key exists" mirror in sync with the credential file. This
        // is a plain file read: no Keychain, no prompts.
        state.settings.reconcileAPIKeyState()

        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--doctor") {
            Self.printDiagnostics(state: state)
            exit(0)
        }
        if arguments.contains("--selftest") {
            // Needs a running run loop for async URLSession.
            Task { @MainActor in
                let code = await Self.runSelfTest(state: state)
                exit(code)
            }
            return
        }

        let controller = CommandBarController(state: state)
        commandBar = controller
        controller.connect()
        state.onOpenSettings = { [weak self] in self?.showSettings() }
        state.bootstrap()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        SkydeckLog.info("app launched version=\(version) pid=\(ProcessInfo.processInfo.processIdentifier)")

        // First launch, cleared key, or missing grants: surface the command
        // bar so setup is visible instead of the app looking dead.
        if !state.canRunAgent || !state.hasRequiredPermissions {
            controller.show()
        }
    }

    private func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(state: state)))
            window.title = "Skydeck Settings"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = NSWindowController(window: window)
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Diagnostics

    /// Headless self-check: `Skydeck --doctor`
    private static func printDiagnostics(state: AppState) {
        let mic: String
        switch AVAudioApplication.shared.recordPermission {
        case .granted: mic = "granted"
        case .denied: mic = "denied"
        case .undetermined: mic = "undetermined"
        @unknown default: mic = "unknown"
        }
        let speech: String
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speech = "authorized"
        case .denied: speech = "denied"
        case .restricted: speech = "restricted"
        case .notDetermined: speech = "notDetermined"
        @unknown default: speech = "unknown"
        }
        print("""
        Skydeck doctor
          bundle            \(Bundle.main.bundleIdentifier ?? "<none>") @ \(Bundle.main.bundlePath)
          screenRecording   \(CGPreflightScreenCaptureAccess())
          accessibility     \(AccessibilityExecutor.hasAccessibilityPermission())
          microphone        \(mic)
          speechRecognition \(speech)
          voice             \(state.voice.diagnostics)
          onDeviceModel     \(LocalFoundationModelClient.availabilityDescription)
          apiKeyStored      \(state.settings.hasStoredAPIKey)
          credentialsFile   \(CredentialStore.live.fileURL.path)
          baseURL           \(state.settings.baseURL)
          model             \(state.settings.modelID)
          alwaysListen      \(state.settings.alwaysListen)
          mainDisplay       \(CGMainDisplayID()) \(CGDisplayBounds(CGMainDisplayID()))
          log               \(SkydeckLog.logPath)
        """)
    }

    /// Live end-to-end check that runs *inside* the app bundle so TCC and the
    /// bundle identity attribute correctly: `Skydeck --selftest`.
    ///
    /// 1. Reads the API key from the private credential file (never prints it).
    /// 2. Calls `GET /key` to verify authentication and the free-tier counter.
    /// 3. Sends one tiny vision + tool-call request and checks that the model
    ///    can see a blue square and invoke the `probe` tool.
    ///
    /// Flags: `--model <id>` override, `--text-only`, `--no-tools`.
    /// Exit code 0 = pass, 1 = model problem, 2 = no key / unreadable file.
    private static func runSelfTest(state: AppState) async -> Int32 {
        let settings = state.settings
        let arguments = ProcessInfo.processInfo.arguments
        var model = settings.modelID
        if let index = arguments.firstIndex(of: "--model"), index + 1 < arguments.count {
            model = arguments[index + 1]
        }
        let textOnly = arguments.contains("--text-only")
        let noTools = arguments.contains("--no-tools")
        print("Skydeck selftest")
        print("  baseURL      \(settings.baseURL)")
        print("  model        \(model)\(model == settings.modelID ? "" : " (override)")")
        print("  voice        \(state.voice.diagnostics)")

        settings.prepareForCredentialRead()
        guard let key = settings.apiKey, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if let failure = settings.lastCredentialError {
                print("  credentials  UNREADABLE — \(failure)")
            } else {
                print("  credentials  no API key saved")
            }
            print("  result       FAIL (paste an OpenRouter API key into Skydeck once)")
            SkydeckLog.error("selftest: no usable api key")
            return 2
        }
        settings.markAPIKeyConfigured()
        print("  credentials  ok (key length \(key.count), value not printed)")
        let whatsapp = AppLauncher.resolveApp(named: "WhatsApp")?.name ?? "not installed (falls back to web)"
        let chrome = AppLauncher.resolveApp(named: "Chrome")?.name ?? "not installed"
        print("  app lookup   WhatsApp → \(whatsapp); Chrome → \(chrome)")
        var problems = 0

        // 1. Authentication + free-tier counter.
        if let keyEndpoint = settings.keyEndpoint {
            do {
                let client = OpenRouterClient(
                    retryPolicy: RetryPolicy(maxAttempts: 2, baseDelay: 0.5, maxDelay: 2, jitterFraction: 0)
                )
                let usage = try await client.fetchFreeTierUsage(apiKey: key, keyEndpoint: keyEndpoint)
                settings.markAPIKeyConfigured()
                print("  /key         ok — free daily requests used \(usage.used)/\(usage.limit)")
            } catch {
                print("  /key         FAIL — \(error.localizedDescription)")
                SkydeckLog.error("selftest /key failed: \(error.localizedDescription)")
                problems += 1
            }
        }

        // 2. Vision + tool calling on the configured model.
        guard let endpoint = settings.chatEndpoint else {
            print("  chat         FAIL — invalid base URL")
            return 1
        }
        let probeTool = ToolDefinition(
            name: "probe",
            description: "Report what you see in the attached image.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "value": .object([
                        "type": .string("string"),
                        "description": .string("The shape and color you see, e.g. \"blue square\".")
                    ])
                ]),
                "required": .array([.string("value")])
            ])
        )
        let messages: [ChatMessage]
        if textOnly {
            messages = [
                .system("You are a capability probe. Always use the provided tool."),
                .user(noTools ? "Reply with the single word PONG." : "Call `probe` with value = \"ok\".")
            ]
        } else {
            messages = [
                .system("You are a capability probe. Always use the provided tool."),
                .observation(
                    "Look at this image and call `probe` with value = the shape and its color (for example \"red circle\").",
                    jpegData: Self.probeJPEG()
                )
            ]
        }
        print("  probe        \(textOnly ? "text-only" : "image") · \(noTools ? "no tools" : "tool calling")")
        let body = ChatRequest(
            model: model,
            messages: messages,
            tools: noTools ? [] : [probeTool],
            toolChoice: "auto",
            temperature: 0.1,
            maxTokens: 300
        )
        let call = ChatCompletionCall(endpoint: endpoint, apiKey: key, body: body)
        let started = Date()
        do {
            let client = OpenRouterClient(
                retryPolicy: RetryPolicy(maxAttempts: 2, baseDelay: 1.0, maxDelay: 3.0, jitterFraction: 0)
            )
            let response = try await client.complete(call)
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            settings.markAPIKeyConfigured()
            print("  chat         ok in \(seconds)s — served by \(response.model ?? "unknown")")
            let answer = (response.toolCalls.first?.function.arguments ?? response.content ?? "")
            let lowered = answer.lowercased()
            if noTools {
                print("  content      \((response.content ?? "").prefix(160))")
            } else if let toolCall = response.toolCalls.first {
                print("  tools        ok — called \(toolCall.function.name) \(toolCall.function.arguments.prefix(120))")
            } else {
                print("  tools        FAIL — no tool call returned (content: \((response.content ?? "").prefix(160)))")
                problems += 1
            }
            if textOnly {
                print("  vision       skipped (text-only probe)")
            } else {
                let sawShape = lowered.contains("blue") || lowered.contains("square") || lowered.contains("rectangle")
                if sawShape {
                    print("  vision       ok — identified the blue square")
                } else {
                    print("  vision       FAIL — expected a blue square, got: \(answer.prefix(120))")
                    problems += 1
                }
            }
            if let usage = response.usage {
                print("  usage        \(usage.totalTokens) tokens")
            }
        } catch {
            print("  chat         FAIL — \(error.localizedDescription)")
            SkydeckLog.error("selftest chat failed: \(error.localizedDescription)")
            problems += 1
        }

        print(problems == 0 ? "  result       PASS" : "  result       FAIL (\(problems) problem\(problems == 1 ? "" : "s"))")
        SkydeckLog.info("selftest finished problems=\(problems)")
        return problems == 0 ? 0 : 1
    }

    /// 512×384 JPEG: a blue square on a light background, like a scaled-down
    /// screenshot. Built in memory.
    private static func probeJPEG() -> Data? {
        let width = 512, height = 384
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor(calibratedWhite: 0.93, alpha: 1).setFill()
        NSRect(x: 24, y: 24, width: width - 48, height: 40).fill()
        NSColor(calibratedRed: 0.05, green: 0.25, blue: 0.95, alpha: 1).setFill()
        NSRect(x: 196, y: 122, width: 120, height: 120).fill()
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}

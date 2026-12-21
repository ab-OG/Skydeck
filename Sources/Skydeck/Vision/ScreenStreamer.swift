import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Pull-based ScreenCaptureKit capture. The agent loop asks for a frame after
/// every action (and on a cadence while it thinks); unchanged screens are
/// dropped by frame-diffing so no tokens or memory are spent on them.
///
/// Why pull instead of a long-lived `SCStream`: the model must always see the
/// screen *after* its last action, never a stale queued frame, and a one-shot
/// `SCScreenshotManager` capture retains exactly one bitmap at a time.
@MainActor
final class ScreenStreamer {
    private var cachedDisplay: SCDisplay?
    private var cachedAt: Date?
    private var lastThumbnail: JPEGFramer.Thumbnail?
    private var lastFrame: ScreenFrame?
    private var sequence: UInt64 = 0
    private let displayCacheLifetime: TimeInterval = 10

    var lastSentFrame: ScreenFrame? { lastFrame }

    /// Synchronous TCC preflight. Triggers the system prompt at most once.
    static func ensurePermission(promptIfNeeded: Bool = true) -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if promptIfNeeded {
            return CGRequestScreenCaptureAccess()
        }
        return false
    }

    func resetDiffBaseline() {
        lastThumbnail = nil
        lastFrame = nil
    }

    /// Captures the target display, returning nil when the screen has not
    /// meaningfully changed since the last returned frame (unless forced).
    func captureFrame(
        configuration: CaptureConfiguration,
        displayID: CGDirectDisplayID? = nil,
        force: Bool = false
    ) async throws -> ScreenFrame? {
        guard Self.ensurePermission() else { throw CaptureError.permissionDenied }

        let display = try await targetDisplay(displayID: displayID)

        let aspect = display.frame.height / max(display.frame.width, 1)
        let configurationSC = SCStreamConfiguration()
        let targetWidth = min(configuration.maxImageWidth, Int(display.frame.width) * 2)
        configurationSC.width = max(targetWidth, 320)
        configurationSC.height = max(Int(CGFloat(configurationSC.width) * aspect), 200)
        configurationSC.scalesToFit = true
        configurationSC.showsCursor = false
        configurationSC.pixelFormat = kCVPixelFormatType_32BGRA
        configurationSC.queueDepth = 1

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])

        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configurationSC
            )
        } catch {
            // A display change invalidates the cache; retry once with fresh content.
            cachedDisplay = nil
            throw CaptureError.captureFailed(error.localizedDescription)
        }

        guard let encoded = JPEGFramer.encode(
            cgImage,
            maxWidth: configuration.maxImageWidth,
            quality: configuration.jpegQuality
        ) else {
            throw CaptureError.encodingFailed
        }

        let score: Double
        if let lastThumbnail {
            score = JPEGFramer.changeScore(between: lastThumbnail, and: encoded.thumbnail)
        } else {
            score = 1.0
        }

        if !force, lastFrame != nil, score < configuration.changeThreshold {
            return nil
        }

        sequence += 1
        let geometry = DisplayGeometry(
            displayID: display.displayID,
            cgBounds: display.frame,
            pixelWidth: encoded.frame.width,
            pixelHeight: encoded.frame.height
        )
        let frame = ScreenFrame(
            jpegData: encoded.frame.data,
            geometry: geometry,
            capturedAt: Date(),
            sequence: sequence,
            changeScore: score
        )
        lastThumbnail = encoded.thumbnail
        lastFrame = frame
        return frame
    }

    private func targetDisplay(displayID: CGDirectDisplayID?) async throws -> SCDisplay {
        if let cachedDisplay, let cachedAt, Date().timeIntervalSince(cachedAt) < displayCacheLifetime {
            if displayID == nil || cachedDisplay.displayID == displayID {
                return cachedDisplay
            }
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else { throw CaptureError.noDisplay }
        let wanted = displayID ?? CGMainDisplayID()
        let display = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays[0]
        cachedDisplay = display
        cachedAt = Date()
        return display
    }
}

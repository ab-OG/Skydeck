import Foundation
import CoreGraphics

// MARK: - Display geometry

/// Maps between pixels in the compressed observation image and global
/// CoreGraphics display coordinates (points, top-left origin).
struct DisplayGeometry: Sendable, Equatable, Hashable, Codable {
    var displayID: UInt32
    /// Global CoreGraphics bounds of the display in points. Origin is the
    /// top-left corner of the primary display; Y grows downward.
    var cgBounds: CGRect
    /// Dimensions of the JPEG actually sent to the model.
    var pixelWidth: Int
    var pixelHeight: Int

    func globalPoint(forImagePoint point: CGPoint) -> CGPoint {
        let scaleX = cgBounds.width / CGFloat(max(pixelWidth, 1))
        let scaleY = cgBounds.height / CGFloat(max(pixelHeight, 1))
        return CGPoint(
            x: cgBounds.minX + point.x * scaleX,
            y: cgBounds.minY + point.y * scaleY
        )
    }

    func imagePoint(forGlobalPoint point: CGPoint) -> CGPoint {
        let scaleX = CGFloat(max(pixelWidth, 1)) / max(cgBounds.width, 1)
        let scaleY = CGFloat(max(pixelHeight, 1)) / max(cgBounds.height, 1)
        return CGPoint(
            x: (point.x - cgBounds.minX) * scaleX,
            y: (point.y - cgBounds.minY) * scaleY
        )
    }

    func clampedImagePoint(x: Double, y: Double) -> CGPoint {
        CGPoint(
            x: min(max(x, 0), Double(max(pixelWidth - 1, 0))),
            y: min(max(y, 0), Double(max(pixelHeight - 1, 0)))
        )
    }

    func globalPoint(forImageX x: Double, y: Double) -> CGPoint {
        globalPoint(forImagePoint: clampedImagePoint(x: x, y: y))
    }
}

// MARK: - Screen frames

/// One compressed, in-memory screen observation. `jpegData` is the only
/// retained bitmap; base64 is produced on demand while building a request.
struct ScreenFrame: Sendable, Equatable {
    var jpegData: Data
    var geometry: DisplayGeometry
    var capturedAt: Date
    var sequence: UInt64
    /// Mean absolute difference from the previous sampled frame, 0...1.
    var changeScore: Double

    var base64ByteCount: Int {
        ((jpegData.count + 2) / 3) * 4
    }
}

enum CaptureError: Error, LocalizedError, Sendable, Equatable {
    case permissionDenied
    case noDisplay
    case captureFailed(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required. Grant it in System Settings → Privacy & Security → Screen & System Audio Recording, then relaunch Skydeck."
        case .noDisplay:
            return "No display is available to capture."
        case .captureFailed(let message):
            return "Screen capture failed: \(message)"
        case .encodingFailed:
            return "The screenshot could not be compressed to JPEG."
        }
    }
}

// MARK: - Accessibility snapshot

/// Compact rectangle, encoded as `[x, y, width, height]` in global CG points.
struct AXRect: Codable, Sendable, Equatable, Hashable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.w = Double(rect.size.width)
        self.h = Double(rect.size.height)
    }

    var cgRect: CGRect { CGRect(x: x, y: y, width: w, height: h) }
    var center: CGPoint { CGPoint(x: x + w / 2, y: y + h / 2) }

    func intersects(_ other: CGRect) -> Bool {
        cgRect.intersects(other)
    }
}

extension AXRect {
    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        x = try container.decode(Double.self)
        y = try container.decode(Double.self)
        w = try container.decode(Double.self)
        h = try container.decode(Double.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        try container.encode(x)
        try container.encode(y)
        try container.encode(w)
        try container.encode(h)
    }
}

/// One visible element from the frontmost app's accessibility tree.
struct AXElementInfo: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let role: String
    let subrole: String?
    let title: String?
    let label: String?
    let value: String?
    let placeholder: String?
    let enabled: Bool?
    let focused: Bool?
    let frame: AXRect?
    let actions: [String]?

    /// Best human-readable name for overlays, safety checks and tool logs.
    var displayName: String {
        for candidate in [title, label, placeholder, value] {
            if let candidate {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return role.replacingOccurrences(of: "AX", with: "")
    }
}

/// Result of dumping the visible accessibility tree for the target app.
struct AXSnapshot: Sendable, Equatable {
    /// Identity of this observation. Executing an element action from an
    /// older snapshot is rejected by the executor.
    var id: UUID
    var appName: String
    var bundleID: String?
    var pid: Int32
    var windowTitle: String?
    var windowFrame: AXRect?
    var focusedElementID: String?
    var focusedRole: String?
    var elements: [AXElementInfo]
    var capturedAt: Date

    func element(id: String) -> AXElementInfo? {
        elements.first(where: { $0.id == id })
    }

    var focusedElement: AXElementInfo? {
        if let focusedElementID, let element = element(id: focusedElementID) {
            return element
        }
        return elements.first(where: { $0.focused == true })
    }

    /// Sorted-key JSON without whitespace, omitting nil fields.
    func compactJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(elements),
              let text = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return text
    }

    /// Short text description used in prompts when no tree is available.
    func summaryLine() -> String {
        let title = windowTitle?.isEmpty == false ? windowTitle! : "Untitled window"
        return "\(appName) — \(title) (\(elements.count) visible elements)"
    }
}

/// A running, non-Skydeck application that actions can target.
struct TargetApp: Sendable, Equatable {
    var pid: Int32
    var name: String
    var bundleID: String?
}

// MARK: - Geometry helpers

extension CGPoint {
    func distance(to other: CGPoint) -> CGFloat {
        hypot(other.x - x, other.y - y)
    }
}

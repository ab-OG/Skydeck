import Foundation

/// Builds the compact per-step observation that accompanies each screenshot.
enum PromptBuilder {
    static func observationText(
        step: Int,
        goal: String,
        snapshot: AXSnapshot?,
        frame: ScreenFrame,
        steering: String?
    ) -> String {
        var lines: [String] = []
        lines.append("STEP \(step) — FRESH SCREEN OBSERVATION")
        // Re-anchor the goal every step: long computer-use histories make the
        // model drift into "what else could I do" instead of the actual task.
        lines.append("GOAL (unchanged): \(clip(goal, to: 160))")
        if let steering, !steering.isEmpty {
            lines.append("USER STEERING (highest priority, adjust your plan): \(steering)")
        }

        let geometry = frame.geometry
        lines.append(
            "Screenshot: \(geometry.pixelWidth)x\(geometry.pixelHeight) px covering display \(geometry.displayID) " +
            "(\(Int(geometry.cgBounds.width))x\(Int(geometry.cgBounds.height)) pt, origin at \(Int(geometry.cgBounds.minX)),\(Int(geometry.cgBounds.minY))). " +
            "Coordinates x/y are pixels in this image, top-left origin."
        )

        if let snapshot {
            let title = snapshot.windowTitle?.isEmpty == false ? " — \"\(snapshot.windowTitle!)\"" : ""
            let focused = snapshot.focusedElement.map { " Focused element: \($0.id) (\($0.role))\($0.displayName.isEmpty ? "" : " \"\(clip($0.displayName, to: 60))\"")" } ?? ""
            lines.append("Frontmost app: \(snapshot.appName)\(title) (pid \(snapshot.pid)).\(focused)")
            lines.append("AX MAP (element IDs are valid only for this observation):")
            lines.append(snapshot.compactJSON())
        } else {
            lines.append("AX MAP: unavailable (Accessibility tree could not be read; use screenshot coordinates or keyboard shortcuts).")
        }

        lines.append("Decide the single best next tool call.")
        return lines.joined(separator: "\n")
    }

    static func openingObservationText(
        goal: String,
        snapshot: AXSnapshot?,
        frame: ScreenFrame
    ) -> String {
        var lines: [String] = []
        lines.append("GOAL")
        lines.append(goal)
        lines.append("")
        lines.append("FIRST SCREEN OBSERVATION")
        let geometry = frame.geometry
        lines.append(
            "Screenshot: \(geometry.pixelWidth)x\(geometry.pixelHeight) px covering display \(geometry.displayID) " +
            "(\(Int(geometry.cgBounds.width))x\(Int(geometry.cgBounds.height)) pt). Coordinates x/y are pixels in this image, top-left origin."
        )
        if let snapshot {
            let title = snapshot.windowTitle?.isEmpty == false ? " — \"\(snapshot.windowTitle!)\"" : ""
            let focused = snapshot.focusedElement.map { " Focused element: \($0.id) (\($0.role))." } ?? ""
            lines.append("Frontmost app: \(snapshot.appName)\(title) (pid \(snapshot.pid)).\(focused)")
            lines.append("AX MAP (element IDs are valid only for this observation):")
            lines.append(snapshot.compactJSON())
        } else {
            lines.append("AX MAP: unavailable. Use screenshot coordinates or keyboard shortcuts.")
        }
        lines.append("")
        lines.append("Begin now: call exactly one tool.")
        return lines.joined(separator: "\n")
    }

    static func textOnlyObservation(
        step: Int,
        goal: String,
        snapshot: AXSnapshot?,
        steering: String?
    ) -> String {
        var lines = ["STEP \(step) — screen pixels unchanged since the previous screenshot (no new image attached)."]
        lines.append("If you just acted, that action had no visible effect: do not repeat it blindly; check the AX map or try another approach.")
        lines.append("GOAL (unchanged): \(clip(goal, to: 160))")
        if let steering, !steering.isEmpty {
            lines.append("USER STEERING (highest priority, adjust your plan): \(steering)")
        }
        if let snapshot {
            let focused = snapshot.focusedElement.map { " Focused element: \($0.id) (\($0.role))." } ?? ""
            lines.append("Frontmost app: \(snapshot.appName) (pid \(snapshot.pid)).\(focused)")
            lines.append("AX MAP (element IDs are valid only for this observation):")
            lines.append(snapshot.compactJSON())
        }
        lines.append("Continue with the single best next tool call.")
        return lines.joined(separator: "\n")
    }

    static func clip(_ text: String, to limit: Int) -> String {
        if text.count <= limit { return text }
        return String(text.prefix(limit)) + "…"
    }
}

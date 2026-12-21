import AppKit
import SwiftUI

/// A click-through, always-on-top canvas for agent annotations. It never
/// becomes key or main, ignores mouse events, and opts out of screen capture
/// so the agent never sees its own drawings.
@MainActor
final class OverlayWindow {
    private(set) var panel: NSPanel?
    let state: OverlayState

    init(state: OverlayState = OverlayState()) {
        self.state = state
    }

    var isVisible: Bool { panel?.isVisible == true }

    /// Creates (or reuses) a borderless panel covering every screen.
    func ensurePanel() -> NSPanel {
        let union = NSScreen.screens.reduce(CGRect.zero) { partial, screen in
            partial.union(screen.frame)
        }
        let frame = union.isEmpty ? CGRect(x: 0, y: 0, width: 1440, height: 900) : union

        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.acceptsMouseMovedEvents = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.sharingType = .none

        let hosting = NSHostingController(rootView: OverlayCanvasView(state: state))
        hosting.view.frame = CGRect(origin: .zero, size: frame.size)
        panel.contentViewController = hosting
        panel.setFrame(frame, display: false)
        panel.orderFrontRegardless()
        self.panel = panel
        return panel
    }

    func show() {
        _ = ensurePanel()
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func clear() {
        state.clear()
    }

    /// Brief, click-through confirmation such as "Opened WhatsApp".
    func toast(_ text: String) {
        show()
        let id = UUID()
        state.add(.toast(id: id, text: text, createdAt: Date()))
        Task { @MainActor [weak state] in
            try? await Task.sleep(for: .seconds(2.8))
            state?.annotations.removeAll { $0.id == id }
        }
    }

    func highlight(frame: CGRect, label: String) {
        show()
        state.add(
            .highlight(
                id: UUID(),
                rect: frame,
                label: label,
                color: .cyan,
                createdAt: Date()
            )
        )
    }

    func removeHighlight(id: UUID) {
        state.annotations.removeAll { $0.id == id }
    }

    func arrow(from: CGPoint, to: CGPoint, label: String?) {
        show()
        state.add(.arrow(id: UUID(), from: from, to: to, label: label, createdAt: Date()))
    }

    func circle(center: CGPoint, radius: CGFloat, label: String?) {
        show()
        state.add(.circle(id: UUID(), center: center, radius: radius, label: label, createdAt: Date()))
    }

    func annotationCount() -> Int { state.annotations.count }
}

// MARK: - State

enum OverlayAnnotation: Identifiable, Equatable {
    case highlight(id: UUID, rect: CGRect, label: String, color: Color, createdAt: Date)
    case arrow(id: UUID, from: CGPoint, to: CGPoint, label: String?, createdAt: Date)
    case circle(id: UUID, center: CGPoint, radius: CGFloat, label: String?, createdAt: Date)
    case toast(id: UUID, text: String, createdAt: Date)

    var id: UUID {
        switch self {
        case .highlight(let id, _, _, _, _): return id
        case .arrow(let id, _, _, _, _): return id
        case .circle(let id, _, _, _, _): return id
        case .toast(let id, _, _): return id
        }
    }

    var createdAt: Date {
        switch self {
        case .highlight(_, _, _, _, let date): return date
        case .arrow(_, _, _, _, let date): return date
        case .circle(_, _, _, _, let date): return date
        case .toast(_, _, let date): return date
        }
    }

    var label: String? {
        switch self {
        case .highlight(_, _, let label, _, _): return label
        case .arrow(_, _, _, let label, _): return label
        case .circle(_, _, _, let label, _): return label
        case .toast(_, let text, _): return text
        }
    }
}

@MainActor
@Observable
final class OverlayState {
    var annotations: [OverlayAnnotation] = []
    /// Annotations fade automatically so stale guides never linger.
    var lifetime: TimeInterval = 12
    @ObservationIgnored private var pruneTask: Task<Void, Never>?

    func add(_ annotation: OverlayAnnotation) {
        annotations.append(annotation)
        prune()
        pruneTask?.cancel()
        pruneTask = Task { @MainActor [weak self] in
            let lifetime = self?.lifetime ?? 12
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled else { return }
            self?.prune()
        }
    }

    func clear() {
        annotations.removeAll()
    }

    func prune() {
        let cutoff = Date().addingTimeInterval(-lifetime)
        annotations.removeAll { $0.createdAt < cutoff }
    }
}

// MARK: - Canvas

struct OverlayCanvasView: View {
    @Bindable var state: OverlayState

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(state.annotations) { annotation in
                AnnotationShape(annotation: annotation)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct AnnotationShape: View {
    let annotation: OverlayAnnotation

    var body: some View {
        GeometryReader { proxy in
            switch annotation {
            case .highlight(_, let rect, let label, let color, _):
                let local = localRect(rect, in: proxy)
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(color.opacity(0.14))
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(color, lineWidth: 2.5)
                        .shadow(color: color.opacity(0.9), radius: 8)
                    CalloutLabel(text: label, color: color)
                        .offset(x: local.minX, y: max(local.minY - 30, 4))
                }
                .frame(width: local.width, height: local.height)
                .offset(x: local.minX, y: local.minY)
                .transition(.opacity)
            case .arrow(_, let from, let to, let label, _):
                let localFrom = localPoint(from, in: proxy)
                let localTo = localPoint(to, in: proxy)
                ZStack(alignment: .topLeading) {
                    ArrowShape(from: localFrom, to: localTo)
                        .stroke(Color.cyan, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [7, 5]))
                        .shadow(color: .cyan.opacity(0.8), radius: 6)
                    if let label {
                        CalloutLabel(text: label, color: .cyan)
                            .offset(x: localTo.x + 12, y: localTo.y + 8)
                    }
                }
            case .circle(_, let center, let radius, let label, _):
                let localCenter = localPoint(center, in: proxy)
                ZStack(alignment: .topLeading) {
                    Circle()
                        .strokeBorder(Color.orange, lineWidth: 2.5)
                        .frame(width: radius * 2, height: radius * 2)
                        .offset(x: localCenter.x - radius, y: localCenter.y - radius)
                        .shadow(color: .orange.opacity(0.8), radius: 8)
                    if let label {
                        CalloutLabel(text: label, color: .orange)
                            .offset(x: localCenter.x + radius + 8, y: localCenter.y - 8)
                    }
                }
            case .toast(_, let text, _):
                VStack {
                    Spacer()
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.cyan)
                        Text(text)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(.black.opacity(0.82))
                            .overlay(Capsule().strokeBorder(.cyan.opacity(0.45), lineWidth: 0.8))
                    )
                    .shadow(color: .black.opacity(0.4), radius: 12, y: 6)
                    .padding(.bottom, 120)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Global CG coordinates (top-left origin, Y down) → SwiftUI local space
    /// with the same top-left origin.
    private func localPoint(_ point: CGPoint, in proxy: GeometryProxy) -> CGPoint {
        CGPoint(x: point.x - proxy.frame(in: .global).minX, y: point.y - proxy.frame(in: .global).minY)
    }

    private func localRect(_ rect: CGRect, in proxy: GeometryProxy) -> CGRect {
        let origin = localPoint(rect.origin, in: proxy)
        return CGRect(origin: origin, size: rect.size)
    }
}

private struct CalloutLabel: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(color.opacity(0.88))
            )
            .fixedSize()
    }
}

private struct ArrowShape: Shape {
    var from: CGPoint
    var to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: from)
        let control = CGPoint(x: (from.x + to.x) / 2, y: min(from.y, to.y) - 40)
        path.addQuadCurve(to: to, control: control)

        let angle = atan2(to.y - control.y, to.x - control.x)
        let headLength: CGFloat = 14
        let headAngle: CGFloat = .pi / 7
        let left = CGPoint(
            x: to.x - headLength * cos(angle - headAngle),
            y: to.y - headLength * sin(angle - headAngle)
        )
        let right = CGPoint(
            x: to.x - headLength * cos(angle + headAngle),
            y: to.y - headLength * sin(angle + headAngle)
        )
        path.move(to: to)
        path.addLine(to: left)
        path.move(to: to)
        path.addLine(to: right)
        return path
    }
}

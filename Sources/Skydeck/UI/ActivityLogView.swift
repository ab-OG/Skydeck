import SwiftUI

/// Full run log: every goal, thought, action, approval and error with time.
struct ActivityLogView: View {
    let state: AppState

    private var entries: [TimelineEntry] {
        state.agent?.timeline ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                StatBadge(title: "Steps", value: "\(state.agent?.step ?? 0)")
                StatBadge(title: "Requests", value: "\(state.settings.sessionRequests)")
                StatBadge(title: "Tokens", value: "\(state.settings.sessionTokens)")
                StatBadge(
                    title: "Free left",
                    value: state.settings.dailyRequestsRemaining.map(String.init) ?? "–"
                )
                Spacer()
            }
            .padding(12)

            Divider()

            if entries.isEmpty {
                ContentUnavailableView(
                    "No activity yet",
                    systemImage: "list.bullet.rectangle",
                    description: Text("Start a task from the command bar (⌃Space).")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(entries) { entry in
                                TimelineRow(entry: entry)
                                    .id(entry.id)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: entries.count) { _, _ in
                        if let last = entries.last {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct StatBadge: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
        }
    }
}

struct TimelineRow: View {
    let entry: TimelineEntry

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 16, height: 16)
                .background(Circle().fill(color.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(entry.title)
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Text(entry.timestamp, format: .dateTime.hour().minute().second())
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                if let detail = entry.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
    }

    private var icon: String {
        switch entry.kind {
        case .goal: return "target"
        case .steer: return "arrow.turn.up.right"
        case .thought: return "brain"
        case .action: return "cursorarrow.click"
        case .approval: return "hand.raised.fill"
        case .success: return "checkmark.seal.fill"
        case .error: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var color: Color {
        switch entry.kind {
        case .goal: return .cyan
        case .steer: return .purple
        case .thought: return .secondary
        case .action: return .green
        case .approval: return .orange
        case .success: return .cyan
        case .error: return .red
        case .info: return .secondary
        }
    }
}

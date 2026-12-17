import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct SaySoWidgetBundle: WidgetBundle {
    var body: some Widget {
        SaySoLiveActivity()
    }
}

struct SaySoLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PromptActivityAttributes.self) { context in
            ActivityBody(state: context.state)
                .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    PhaseIcon(phase: context.state.phase).font(.title2).padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.phase == .recording {
                        ElapsedText(since: context.state.startedAt).font(.title3)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ActivityBody(state: context.state, showsIcon: false)
                }
            } compactLeading: {
                PhaseIcon(phase: context.state.phase)
            } compactTrailing: {
                if context.state.phase == .recording {
                    ElapsedText(since: context.state.startedAt).frame(maxWidth: 44)
                } else if context.state.phase == .done {
                    Image(systemName: "doc.on.clipboard").foregroundStyle(.green)
                }
            } minimal: {
                PhaseIcon(phase: context.state.phase)
            }
        }
    }
}

private struct ActivityBody: View {
    let state: PromptActivityAttributes.ContentState
    var showsIcon = true

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if showsIcon { PhaseIcon(phase: state.phase).font(.title2) }
            VStack(alignment: .leading, spacing: 4) {
                switch state.phase {
                case .recording:
                    Text("Ich höre zu …").font(.headline)
                    Text("Scroll ruhig im Chat. Fertig = nochmal doppeltippen.").font(.caption).foregroundStyle(.secondary)
                case .processing:
                    Text("Wird formuliert …").font(.headline)
                case .done:
                    Text("In der Zwischenablage – einfügen").font(.headline)
                    // Auf dem gesperrten iPhone ausgeblendet.
                    Text(state.text).font(.caption).lineLimit(3).foregroundStyle(.secondary).privacySensitive()
                case .failed:
                    Text("Hat nicht geklappt").font(.headline)
                    Text(state.text).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if state.phase == .recording {
                Button(intent: ToggleRecordingIntent()) {
                    Label("Fertig", systemImage: "stop.fill")
                }
                .tint(.red)
            }
        }
    }
}

private struct PhaseIcon: View {
    let phase: PromptActivityAttributes.Phase

    var body: some View {
        switch phase {
        case .recording: Image(systemName: "mic.fill").foregroundStyle(.red)
        case .processing: Image(systemName: "ellipsis.circle").foregroundStyle(.orange)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        }
    }
}

private struct ElapsedText: View {
    let since: Date

    var body: some View {
        Text(timerInterval: since...Date.distantFuture, countsDown: false)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
    }
}

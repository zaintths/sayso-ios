import ActivityKit
import Foundation

/// Live Activity (Dynamic Island + Sperrbildschirm) für eine Prompt-Aufnahme.
struct PromptActivityAttributes: ActivityAttributes {
    enum Phase: String, Codable, Hashable {
        case recording, processing, done, failed
    }

    struct ContentState: Codable, Hashable {
        var phase: Phase
        var startedAt: Date
        var text: String
    }
}

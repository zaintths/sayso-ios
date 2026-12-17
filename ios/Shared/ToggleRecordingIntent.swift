import AppIntents

/// Ein Intent für alles: läuft keine Aufnahme, startet er eine; läuft eine, beendet er sie.
/// Damit reicht ein Auslöser (Rückseite doppeltippen / Action Button) und der Stopp-Knopf in der Dynamic Island.
/// Liegt in App und Widget (der Widget-Knopf braucht den Typ); ausgeführt wird er immer im App-Prozess.
struct ToggleRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Prompt aufnehmen"

    init() {}

    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        let controller = await RecordingController.shared
        if await controller.isRecording {
            await controller.stop()
        } else {
            do {
                try await controller.start()
            } catch {
                // iOS blockiert manchmal den Mikrofon-Start aus dem Hintergrund: dann kurz über die App starten.
                throw needsToContinueInForegroundError("SaySo kurz öffnen, um die Aufnahme zu starten.") {
                    try RecordingController.shared.start()
                }
            }
        }
        #endif
        return .result()
    }
}

#if !WIDGET_EXTENSION
extension ToggleRecordingIntent: ForegroundContinuableIntent {}

struct SaySoShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ToggleRecordingIntent(),
            phrases: ["Prompt mit \(.applicationName)", "\(.applicationName) aufnehmen"],
            shortTitle: "Prompt aufnehmen",
            systemImageName: "mic.fill"
        )
    }
}
#endif

import SwiftUI
import UIKit

@main
struct SaySoApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .onOpenURL { url in
                    // Von der SaySo-Tastatur: Mikro bereit machen und gleich aufnehmen.
                    guard url.host == "record", Bridge.consumeAuthorization(maxAge: 30) else { return }
                    Task { @MainActor in
                        if !Permissions.granted { await Permissions.request() }
                        try? RecordingController.shared.start()
                    }
                }
        }
    }
}

struct ContentView: View {
    @ObservedObject private var recorder = RecordingController.shared
    @ObservedObject private var history = History.shared
    @State private var permissionsGranted = Permissions.granted
    @State private var showSettings = AppSettings.token.isEmpty
    @State private var startError: String?

    var body: some View {
        NavigationStack {
            List {
                if recorder.isRecording {
                    Section {
                        Label("Aufnahme läuft. Tippe oben links auf ◀, um zurückzugehen, und rede dort weiter. Gestoppt wird in der Tastatur.",
                              systemImage: "arrow.uturn.backward")
                            .font(.headline)
                    }
                }

                Section {
                    recordButton
                    if let startError { Text(startError).font(.footnote).foregroundStyle(.red) }
                    if case .failed(let message) = recorder.status {
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                }

                if !permissionsGranted {
                    Section {
                        Button("Mikrofon und Spracherkennung erlauben") {
                            Task {
                                await Permissions.request()
                                permissionsGranted = Permissions.granted
                            }
                        }
                    }
                }

                Section("Verlauf") {
                    if history.items.isEmpty {
                        Text("Noch keine Prompts.").foregroundStyle(.secondary)
                    }
                    ForEach(history.items) { item in
                        NavigationLink(value: item) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.final ?? item.prompt).lineLimit(3)
                                Text(item.date, style: .relative).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button("Passt") { Task { await approve(item) } }.tint(.green)
                        }
                    }
                }

                Section {
                    HStack {
                        Image(systemName: recorder.armed ? "mic.fill" : "mic.slash")
                            .foregroundStyle(recorder.armed ? Color.orange : Color.secondary)
                        Text(recorder.armed ? "Mikro bereit" : "Mikro aus")
                        Spacer()
                        Button(recorder.armed ? "Ausschalten" : "Bereit machen") {
                            if recorder.armed { recorder.disarm() } else { try? recorder.arm() }
                        }
                    }
                } footer: {
                    Text("Solange das Mikro bereit ist (oranger Punkt), startet die SaySo-Tastatur ohne App-Wechsel.")
                }

                Section("Tastatur einrichten (einmal)") {
                    Button("Einstellungen öffnen") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                    Text("Dort: Tastaturen → SaySo einschalten → Vollen Zugriff erlauben. Dann in Claude ins Textfeld tippen, Globus-Taste gedrückt halten → SaySo.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("So geht's") {
                    Text("In Claude: Mikro auf der SaySo-Tastatur antippen → reden → nochmal antippen. Der fertige Prompt erscheint im Textfeld – prüfen und selbst senden.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("SaySo")
            .navigationDestination(for: History.Item.self) { PromptDetailView(item: $0) }
            .toolbar {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Einstellungen")
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }

    private var recordButton: some View {
        Button {
            startError = nil
            if recorder.isRecording {
                recorder.stop()
            } else {
                do { try recorder.start() } catch { startError = error.localizedDescription }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: recorder.isRecording ? "stop.circle.fill" : "mic.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(recorder.isRecording ? Color.red : Color.accentColor)
                VStack(alignment: .leading) {
                    switch recorder.status {
                    case .recording(let since):
                        Text("Aufnahme läuft").font(.headline)
                        Text(timerInterval: since...Date.distantFuture, countsDown: false).monospacedDigit()
                    case .processing:
                        Text("Wird formuliert …").font(.headline)
                    default:
                        Text("Aufnahme starten").font(.headline)
                        Text("oder in Claude über die SaySo-Tastatur").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .disabled(recorder.status == .processing || !permissionsGranted)
    }

    private func approve(_ item: History.Item) async {
        let final = item.final ?? item.prompt
        do {
            try await PromptClient.feedback(id: item.id, final: final)
            history.setFinal(final, for: item.id)
        } catch {
            startError = error.localizedDescription
        }
    }
}

/// Prompt ansehen, korrigieren, als Lernbeispiel an den PC schicken.
struct PromptDetailView: View {
    let item: History.Item
    @State private var text: String
    @State private var note: String?

    init(item: History.Item) {
        self.item = item
        _text = State(initialValue: item.final ?? item.prompt)
    }

    var body: some View {
        Form {
            Section("Prompt") {
                TextEditor(text: $text).frame(minHeight: 200)
            }
            Section {
                Button("Kopieren") {
                    UIPasteboard.general.string = text
                    note = "Kopiert."
                }
                Button("Als Lernbeispiel speichern") {
                    Task {
                        do {
                            try await PromptClient.feedback(id: item.id, final: text)
                            History.shared.setFinal(text, for: item.id)
                            note = "Gespeichert – SaySo lernt daraus."
                        } catch {
                            note = error.localizedDescription
                        }
                    }
                }
                if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("Gesprochen") {
                Text(item.raw).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .navigationTitle("Prompt")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var serverURL = AppSettings.serverURL
    @State private var token = AppSettings.token
    @State private var engine = AppSettings.engine
    @State private var keepMic = AppSettings.keepMicMinutes
    @State private var check: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://100.x.x.x:8765", text: $serverURL)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Token aus config.json", text: $token)
                } header: {
                    Text("PC-Server")
                } footer: {
                    Text("Tailscale muss auf dem iPhone verbunden sein.")
                }
                Section("Wer formuliert") {
                    Picker("KI", selection: $engine) {
                        Text("Standard (PC)").tag("")
                        Text("Claude").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Gemini").tag("gemini")
                    }
                }
                Section {
                    Picker("Mikro bereit halten", selection: $keepMic) {
                        Text("10 Minuten").tag(10)
                        Text("1 Stunde").tag(60)
                        Text("4 Stunden").tag(240)
                        Text("Bis ich es ausschalte").tag(0)
                    }
                } footer: {
                    Text("Nach der letzten Aufnahme. Danach öffnet die Tastatur SaySo einmal kurz.")
                }
                Section {
                    Button("Verbindung testen") {
                        save()
                        check = "Teste …"
                        Task {
                            do {
                                try await PromptClient.health()
                                check = "Verbunden."
                            } catch {
                                check = error.localizedDescription
                            }
                        }
                    }
                    if let check { Text(check).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Fertig") {
                    save()
                    dismiss()
                }
            }
        }
    }

    private func save() {
        AppSettings.serverURL = serverURL
        AppSettings.token = token
        AppSettings.engine = engine
        AppSettings.keepMicMinutes = keepMic
    }
}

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
                    HStack {
                        recordButton
                        if recorder.isRecording || recorder.status == .processing {
                            Spacer()
                            Button { recorder.cancel() } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 18, weight: .semibold))
                                    .frame(width: 44, height: 44)
                                    .background(Color(.secondarySystemBackground), in: Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Abbrechen, nichts speichern")
                        }
                    }
                    if !recorder.isRecording, recorder.status != .processing {
                        Button {
                            startError = nil
                            recorder.nextStep()
                        } label: {
                            Label("Nächster Schritt für den aktiven Chat", systemImage: "arrow.forward.circle")
                        }
                    }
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
                    Text("Einstellungen → Allgemein → Tastatur → Tastaturen → Tastatur hinzufügen → SaySo. Dann dort auf SaySo tippen → Vollen Zugriff erlauben. In Claude: Globus-Taste gedrückt halten → SaySo.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("So geht's") {
                    Text("In Claude: Mikro auf der SaySo-Tastatur antippen → reden → nochmal antippen. Der fertige Prompt erscheint im Textfeld – prüfen und selbst senden. ✕ verwirft die Aufnahme. „Nächster Schritt“ schreibt ohne Diktat den nächsten Prompt für den gewählten Chat. „ABC“ wechselt zum normalen Tippen, die Mikro-Taste oben zurück zum Diktat.")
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
    @State private var engines: [EngineInfo] = []
    @State private var selection: ModelSelection?
    @State private var modelNote: String?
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
                Section {
                    if let sel = selection, let engine = engines.first(where: { $0.id == sel.engine }) {
                        Picker("Anbieter", selection: Binding(get: { sel.engine }, set: { id in
                            guard let e = engines.first(where: { $0.id == id }), let m = e.models.first else { return }
                            choose(ModelSelection(engine: id, model: m.id, effort: m.efforts.contains("medium") ? "medium" : m.efforts.first ?? ""))
                        })) {
                            ForEach(engines, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        Picker("Modell", selection: Binding(get: { sel.model }, set: { id in
                            let m = engine.models.first { $0.id == id }
                            let effort = m?.efforts.contains(sel.effort) == true ? sel.effort : (m?.efforts.contains("medium") == true ? "medium" : m?.efforts.first ?? "")
                            choose(ModelSelection(engine: sel.engine, model: id, effort: effort))
                        })) {
                            ForEach(engine.models, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        if let efforts = engine.models.first(where: { $0.id == sel.model })?.efforts, !efforts.isEmpty {
                            Picker("Denkstufe", selection: Binding(get: { sel.effort }, set: { e in
                                choose(ModelSelection(engine: sel.engine, model: sel.model, effort: e))
                            })) {
                                ForEach(efforts, id: \.self) { Text(Self.effortName($0)).tag($0) }
                            }
                        }
                    } else {
                        Text(modelNote ?? "Lade Modelle vom PC …").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Wer formuliert")
                } footer: {
                    Text("Nur was auf dem PC installiert ist. Gilt für iPhone und PC gleichermaßen.")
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
            .task { await loadModels() }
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

    private func loadModels() async {
        do {
            let r = try await PromptClient.models()
            engines = r.engines
            selection = r.current
        } catch {
            modelNote = "PC nicht erreichbar – Modelle erscheinen, sobald die Verbindung steht."
        }
    }

    private func choose(_ s: ModelSelection) {
        selection = s
        Task {
            do {
                let r = try await PromptClient.select(s)
                engines = r.engines
                selection = r.current
            } catch {
                modelNote = error.localizedDescription
                await loadModels()
            }
        }
    }

    static func effortName(_ e: String) -> String {
        ["low": "Niedrig", "medium": "Mittel", "high": "Hoch", "xhigh": "Sehr hoch", "max": "Maximal"][e] ?? e
    }

    private func save() {
        AppSettings.serverURL = serverURL
        AppSettings.token = token
        AppSettings.keepMicMinutes = keepMic
    }
}

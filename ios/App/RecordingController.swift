import ActivityKit
import AVFoundation
import Speech
import UIKit

/// Hält das Mikrofon "bereit" (Audio-Engine läuft im Hintergrund weiter), damit die SaySo-Tastatur
/// jederzeit eine Aufnahme starten kann – iOS erlaubt keinen Mikrofon-START aus dem Hintergrund,
/// aber eine laufende Engine darf weiterlaufen.
/// Aufnahme → Live-Transkript (on-device) → PC formuliert → Tastatur fügt ein (+ Zwischenablage).
@MainActor
final class RecordingController: ObservableObject {
    static let shared = RecordingController()

    enum Status: Equatable {
        case idle, recording(Date), processing, failed(String)
    }

    @Published private(set) var status: Status = .idle
    @Published private(set) var armed = false
    @Published private(set) var partial = ""

    var isRecording: Bool {
        if case .recording = status { return true }
        return false
    }

    private let engine = AVAudioEngine()
    private let tap = TapBox()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var gotFinal = false
    // iOS beendet eine Erkennung nach Pausen bzw. ~1 Minute oder setzt intern neu an:
    // fertige Abschnitte sammeln, sonst geht der Anfang verloren.
    private var committed = ""
    private var segment = ""
    private var generation = 0
    private var editing: String?
    private var transcript: String { [committed, segment].filter { !$0.isEmpty }.joined(separator: " ") }
    private var lastPartialWrite = Date.distantPast
    private var disarmTask: Task<Void, Never>?
    private var activity: Activity<PromptActivityAttributes>?
    private var startedAt = Date()
    private var runID: String?                  // laufende Verarbeitung; nil = abgebrochen/keine
    private var processing: Task<Void, Never>?

    private init() {
        Bridge.shareServer(url: AppSettings.serverURL, token: AppSettings.token)
        Bridge.observe(.ping) {
            guard RecordingController.shared.armed else { return }
            Bridge.post(.pong)
        }
        Bridge.observe(.toggle) {
            guard Bridge.consumeAuthorization() else { return }
            RecordingController.shared.toggle()
        }
        Bridge.observe(.cancel) {
            guard Bridge.consumeAuthorization() else { return }
            RecordingController.shared.cancel()
        }

        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let ended = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.ended.rawValue
            Task { @MainActor in RecordingController.shared.interrupted(ended: ended) }
        }
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
            Task { @MainActor in RecordingController.shared.restartEngine() }
        }
        center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in RecordingController.shared.disarm() }
        }
    }

    // MARK: Mikrofon bereit halten

    func arm() throws {
        if armed, engine.isRunning { scheduleDisarm(); return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
        try session.setActive(true)
        try startEngine()
        armed = true
        scheduleDisarm()
    }

    func disarm() {
        if isRecording {
            tap.request = nil
            request?.endAudio()
            task?.cancel()
            status = .idle
            Bridge.write(.idle)
        }
        disarmTask?.cancel()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        armed = false
    }

    private func startEngine() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw SaySoError.recordingFailed }
        input.removeTap(onBus: 0)
        let box = tap
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in box.append(buffer) }
        engine.prepare()
        try engine.start()
    }

    private func restartEngine() {
        guard armed else { return }
        engine.stop()
        do { try startEngine() } catch { disarm() }
    }

    private func interrupted(ended: Bool) {
        if !ended {
            if isRecording { stop() }
        } else if armed {
            try? AVAudioSession.sharedInstance().setActive(true)
            restartEngine()
        }
    }

    private func scheduleDisarm() {
        disarmTask?.cancel()
        let minutes = AppSettings.keepMicMinutes
        guard minutes > 0 else { return }
        disarmTask = Task {
            try? await Task.sleep(for: .seconds(Double(minutes) * 60))
            let c = RecordingController.shared
            guard !Task.isCancelled, !c.isRecording, c.status != .processing else { return }
            c.disarm()
        }
    }

    // MARK: Aufnahme

    func toggle() {
        if isRecording { stop() } else { try? start() }
    }

    func start() throws {
        guard !isRecording else { return }
        if status == .processing { throw SaySoError.busy }
        guard Permissions.granted else { throw SaySoError.noPermission }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE")), recognizer.isAvailable else {
            throw SaySoError.speechUnavailable
        }
        startedAt = Date()
        try? startActivity()   // Dynamic Island: klappt nur im Vordergrund oder per Intent – sonst egal
        do {
            try arm()
        } catch {
            end(activity, immediately: true)
            throw error
        }

        partial = ""
        committed = ""
        segment = ""
        gotFinal = false
        editing = Bridge.takeEditTarget()
        self.recognizer = recognizer
        startRecognition()
        status = .recording(startedAt)
        Bridge.write(.recording)
    }

    private func startRecognition() {
        guard let recognizer else { return }
        generation += 1
        let gen = generation
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        task = recognizer.recognitionTask(with: req) { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in RecordingController.shared.recognized(text, isFinal: isFinal, failed: failed, gen: gen) }
        }
        tap.request = req
    }

    private func recognized(_ text: String?, isFinal: Bool, failed: Bool, gen: Int) {
        guard gen == generation else { return }
        if let text, !text.isEmpty {
            // Setzt die Erkennung mitten drin neu an (neuer Text kurz und anders), alten Abschnitt behalten.
            let old = segment.lowercased(), new = text.lowercased()
            if !old.isEmpty, new.count < old.count / 2, !new.hasPrefix(String(old.prefix(5))) {
                committed = transcript
            }
            segment = text
        }
        if isFinal || failed {
            if isRecording {
                committed = transcript
                segment = ""
                startRecognition()   // weiterhören
            } else {
                gotFinal = true
            }
        }
        partial = transcript
        if isRecording, Date().timeIntervalSince(lastPartialWrite) > 0.3 {
            lastPartialWrite = Date()
            Bridge.write(.recording, text: partial)
        }
    }

    func stop() {
        guard isRecording else { return }
        tap.request = nil
        request?.endAudio()
        status = .processing
        Bridge.write(.processing, text: partial)
        update(.processing, text: "Wird formuliert …")
        let current = activity
        let rid = UUID().uuidString
        runID = rid
        processing = Task { await process(activity: current, rid: rid) }
    }

    /// X-Knopf: Aufnahme bzw. Verarbeitung komplett verwerfen – nichts gespeichert, nichts eingefügt, keine Spur am PC.
    func cancel() {
        let rid = runID
        runID = nil
        processing?.cancel()
        processing = nil
        tap.request = nil
        generation += 1                         // späte Ergebnisse der Spracherkennung ignorieren
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        partial = ""
        committed = ""
        segment = ""
        editing = nil
        gotFinal = false
        status = .idle
        Bridge.write(.idle)
        end(activity, immediately: true)
        if let rid { Task { await PromptClient.cancel(rid: rid) } }
        scheduleDisarm()
    }

    /// Ohne Diktat: der PC leitet aus dem aktiven Chat den nächsten Schritt ab (Ergebnis wie gewohnt in Tastatur + Zwischenablage).
    func nextStep() {
        guard !isRecording, status != .processing else { return }
        status = .processing
        Bridge.write(.processing)
        let rid = UUID().uuidString
        runID = rid
        processing = Task {
            do {
                let live = LiveWriter(run: rid, replaces: nil)
                let result = try await PromptClient.refineStream("", rid: rid, next: true) { text in
                    guard RecordingController.shared.runID == rid else { return }
                    live.update(text)
                }
                guard runID == rid else { return }
                runID = nil
                UIPasteboard.general.string = result.prompt
                History.shared.add(.init(id: result.id, date: Date(), raw: "Nächster Schritt", prompt: result.prompt, final: nil))
                status = .idle
                Bridge.write(.done, text: result.prompt, id: result.id, chatName: result.chatName, run: rid)
            } catch {
                guard runID == rid else { return }
                runID = nil
                status = .failed(error.localizedDescription)
                Bridge.write(.failed, text: error.localizedDescription)
            }
        }
    }

    private func process(activity current: Activity<PromptActivityAttributes>?, rid: String) async {
        // Kurz auf das finale Transkript warten (meist < 0,5 s), sonst das letzte Zwischenergebnis nehmen.
        for _ in 0..<30 where !gotFinal { try? await Task.sleep(for: .milliseconds(50)) }
        guard runID == rid else { return }
        task?.cancel()
        task = nil
        request = nil
        let raw = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard !raw.isEmpty else { throw SaySoError.emptyTranscript }
            let edit = editing
            let live = LiveWriter(run: rid, replaces: edit)
            let result = try await PromptClient.refineStream(raw, previous: edit, rid: rid) { text in
                guard RecordingController.shared.runID == rid else { return }
                live.update(text)
            }
            guard runID == rid else { return }   // inzwischen abgebrochen: verwerfen
            runID = nil
            UIPasteboard.general.string = result.prompt
            History.shared.add(.init(id: result.id, date: Date(), raw: raw, prompt: result.prompt, final: nil))
            status = .idle
            Bridge.write(.done, text: result.prompt, id: result.id, replaces: editing, chatName: result.chatName, run: rid)
            update(.done, text: result.prompt, on: current)
        } catch {
            guard runID == rid else { return }
            runID = nil
            status = .failed(error.localizedDescription)
            Bridge.write(.failed, text: error.localizedDescription)
            update(.failed, text: error.localizedDescription, on: current)
        }
        scheduleDisarm()
        try? await Task.sleep(for: .seconds(8))
        end(current, immediately: false)
    }

    // MARK: Live Activity

    private func startActivity() throws {
        for old in Activity<PromptActivityAttributes>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        let state = PromptActivityAttributes.ContentState(phase: .recording, startedAt: startedAt, text: "")
        activity = try Activity.request(
            attributes: PromptActivityAttributes(),
            content: .init(state: state, staleDate: nil),
            pushType: nil
        )
    }

    private func update(_ phase: PromptActivityAttributes.Phase, text: String,
                        on target: Activity<PromptActivityAttributes>? = nil) {
        guard let target = target ?? activity else { return }
        let state = PromptActivityAttributes.ContentState(phase: phase, startedAt: startedAt, text: String(text.prefix(300)))
        Task { await target.update(.init(state: state, staleDate: nil)) }
    }

    private func end(_ target: Activity<PromptActivityAttributes>?, immediately: Bool) {
        guard let target else { return }
        if activity?.id == target.id { activity = nil }
        let policy: ActivityUIDismissalPolicy = immediately ? .immediate : .after(.now.addingTimeInterval(60))
        Task { await target.end(nil, dismissalPolicy: policy) }
    }
}

/// Gibt den live geschriebenen Prompt an die Tastatur weiter (höchstens ~8× pro Sekunde, das reicht fürs Auge).
@MainActor
final class LiveWriter {
    private let run: String
    private let replaces: String?
    private var last = Date.distantPast

    init(run: String, replaces: String?) {
        self.run = run
        self.replaces = replaces
    }

    func update(_ text: String) {
        guard Date().timeIntervalSince(last) > 0.12 else { return }
        last = Date()
        Bridge.write(.processing, replaces: replaces, stream: text, run: run)
    }
}

/// Wird vom Audio-Thread aufgerufen: reicht Puffer an die gerade laufende Erkennung weiter (oder verwirft sie).
final class TapBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SFSpeechAudioBufferRecognitionRequest?

    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return current }
        set { lock.lock(); current = newValue; lock.unlock() }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        request?.append(buffer)
    }
}

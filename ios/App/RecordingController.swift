import ActivityKit
import AVFoundation
import UIKit

/// Aufnahme → Transkript (on-device) → PC formuliert den Prompt → Zwischenablage.
/// Die Live Activity zeigt dabei den Stand in der Dynamic Island.
@MainActor
final class RecordingController: ObservableObject {
    static let shared = RecordingController()

    enum Status: Equatable {
        case idle, recording(Date), processing, failed(String)
    }

    @Published private(set) var status: Status = .idle

    var isRecording: Bool {
        if case .recording = status { return true }
        return false
    }

    private var recorder: AVAudioRecorder?
    private var activity: Activity<PromptActivityAttributes>?
    private var startedAt = Date()
    private let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("sayso-aufnahme.m4a")

    func start() throws {
        guard !isRecording else { return }
        if status == .processing { throw SaySoError.busy }
        startedAt = Date()

        // Live Activity zuerst: AudioRecordingIntent verlangt sie, sonst beendet iOS die Aufnahme.
        try startActivity()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            let rec = try AVAudioRecorder(url: fileURL, settings: settings)
            guard rec.record() else { throw SaySoError.recordingFailed }
            recorder = rec
        } catch {
            end(activity, immediately: true)
            try? AVAudioSession.sharedInstance().setActive(false)
            throw error
        }
        status = .recording(startedAt)
    }

    func stop() {
        guard isRecording, let rec = recorder else { return }
        rec.stop()
        recorder = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        status = .processing
        update(.processing, text: "Wird formuliert …")

        // Nach dem Stopp hat die App keine Audio-Hintergrundzeit mehr: kurz Zeit erbitten.
        let current = activity
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "sayso-process", expirationHandler: nil)
        Task {
            await process(activity: current)
            UIApplication.shared.endBackgroundTask(bgTask)
        }
    }

    private func process(activity current: Activity<PromptActivityAttributes>?) async {
        do {
            let raw = try await Transcriber.transcribe(fileURL)
            let result = try await PromptClient.refine(raw)
            UIPasteboard.general.string = result.prompt
            History.shared.add(.init(id: result.id, date: Date(), raw: raw, prompt: result.prompt, final: nil))
            status = .idle
            update(.done, text: result.prompt, on: current)
        } catch {
            status = .failed(error.localizedDescription)
            update(.failed, text: error.localizedDescription, on: current)
        }
        try? FileManager.default.removeItem(at: fileURL)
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

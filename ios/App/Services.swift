import AVFoundation
import Foundation
import Security
import Speech

enum SaySoError: LocalizedError {
    case busy, recordingFailed, speechUnavailable, noSpeechPermission, emptyTranscript, notConfigured
    case server(String)

    var errorDescription: String? {
        switch self {
        case .busy: "Der letzte Prompt wird noch formuliert."
        case .recordingFailed: "Aufnahme konnte nicht starten."
        case .speechUnavailable: "Spracherkennung gerade nicht verfügbar."
        case .noSpeechPermission: "Spracherkennung ist nicht erlaubt (Einstellungen → SaySo)."
        case .emptyTranscript: "Nichts verstanden – nochmal sprechen."
        case .notConfigured: "Server-Adresse oder Token fehlt (Einstellungen in SaySo)."
        case .server(let message): message
        }
    }
}

// MARK: Berechtigungen

enum Permissions {
    static var granted: Bool {
        AVAudioApplication.shared.recordPermission == .granted && SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    static func request() async {
        _ = await AVAudioApplication.requestRecordPermission()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { _ in cont.resume() }
        }
    }
}

// MARK: Transkript (auf dem iPhone)

enum Transcriber {
    private final class Once { var done = false }

    static func transcribe(_ url: URL) async throws -> String {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw SaySoError.noSpeechPermission }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE")), recognizer.isAvailable else {
            throw SaySoError.speechUnavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        // On-device: kein 1-Minuten-Limit, nichts verlässt das iPhone.
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }

        return try await withCheckedThrowingContinuation { cont in
            let once = Once()
            recognizer.recognitionTask(with: request) { result, error in
                guard !once.done else { return }
                if let error {
                    once.done = true
                    cont.resume(throwing: error)
                } else if let result, result.isFinal {
                    once.done = true
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if text.isEmpty { cont.resume(throwing: SaySoError.emptyTranscript) } else { cont.resume(returning: text) }
                }
            }
        }
    }
}

// MARK: PC-Server (voice-prompt/server.py über Tailscale)

struct RefineResult: Decodable {
    let id: String
    let prompt: String
}

enum PromptClient {
    static func refine(_ text: String) async throws -> RefineResult {
        var body = ["text": text]
        if !AppSettings.engine.isEmpty { body["engine"] = AppSettings.engine }
        let data = try await send("refine", body: body)
        return try JSONDecoder().decode(RefineResult.self, from: data)
    }

    static func feedback(id: String, final: String) async throws {
        _ = try await send("feedback", body: ["id": id, "final": final])
    }

    static func health() async throws {
        _ = try await send("health", body: nil)
    }

    private static func send(_ path: String, body: [String: String]?) async throws -> Data {
        guard let base = URL(string: AppSettings.serverURL), !AppSettings.token.isEmpty else { throw SaySoError.notConfigured }
        var request = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: 150)
        request.setValue(AppSettings.token, forHTTPHeaderField: "X-Token")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw SaySoError.server(message ?? "Server antwortet mit \(code).")
        }
        return data
    }
}

// MARK: Einstellungen (Token im Schlüsselbund)

enum AppSettings {
    static var serverURL: String {
        get { UserDefaults.standard.string(forKey: "serverURL") ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespaces), forKey: "serverURL") }
    }

    /// "" = Standard aus config.json am PC, sonst claude / codex / gemini.
    static var engine: String {
        get { UserDefaults.standard.string(forKey: "engine") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "engine") }
    }

    static var token: String {
        get { Keychain.read("token") ?? "" }
        set { Keychain.write("token", newValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
}

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "sayso", kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ key: String, _ value: String) {
        SecItemDelete(query(key) as CFDictionary)
        guard !value.isEmpty else { return }
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        // Auch bei gesperrtem iPhone lesbar (Aufnahme per Action Button vom Sperrbildschirm).
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }
}

// MARK: Verlauf

@MainActor
final class History: ObservableObject {
    static let shared = History()

    struct Item: Codable, Identifiable, Hashable {
        let id: String
        let date: Date
        let raw: String
        let prompt: String
        var final: String?
    }

    @Published private(set) var items: [Item] = []
    private let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("history.json")

    private init() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved
        }
    }

    func add(_ item: Item) {
        items.insert(item, at: 0)
        items = Array(items.prefix(200))
        save()
    }

    func setFinal(_ final: String, for id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].final = final
        save()
    }

    private func save() {
        try? JSONEncoder().encode(items).write(to: file, options: .atomic)
    }
}

import AVFoundation
import Foundation
import Security
import Speech

enum SaySoError: LocalizedError {
    case busy, recordingFailed, speechUnavailable, noPermission, emptyTranscript, notConfigured
    case server(String)

    var errorDescription: String? {
        switch self {
        case .busy: "Der letzte Prompt wird noch formuliert."
        case .recordingFailed: "Aufnahme konnte nicht starten."
        case .speechUnavailable: "Spracherkennung gerade nicht verfügbar."
        case .noPermission: "Mikrofon/Spracherkennung nicht erlaubt – SaySo öffnen und erlauben."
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

// MARK: PC-Server (voice-prompt/server.py über Tailscale)

struct RefineResult: Decodable {
    let id: String
    let prompt: String
    let chatName: String?
}

/// Anbieter und Modelle, die am PC installiert sind (vom Server ermittelt).
struct ModelInfo: Decodable, Hashable { let id: String; let name: String; let efforts: [String] }
struct EngineInfo: Decodable, Hashable { let id: String; let name: String; let models: [ModelInfo] }
struct ModelSelection: Decodable, Equatable { var engine: String; var model: String; var effort: String }
struct ModelsResponse: Decodable { let engines: [EngineInfo]; let current: ModelSelection }

enum PromptClient {
    static func models() async throws -> ModelsResponse {
        try JSONDecoder().decode(ModelsResponse.self, from: await send("models", body: nil))
    }

    static func select(_ s: ModelSelection) async throws -> ModelsResponse {
        let body = ["engine": s.engine, "model": s.model, "effort": s.effort]
        return try JSONDecoder().decode(ModelsResponse.self, from: await send("select", body: body))
    }

    static func refine(_ text: String, previous: String? = nil, rid: String? = nil, next: Bool = false) async throws -> RefineResult {
        var body = ["text": text]
        if let previous { body["previous"] = previous }
        if let rid { body["rid"] = rid }
        if next { body["mode"] = "next" }
        let data = try await send("refine", body: body)
        return try JSONDecoder().decode(RefineResult.self, from: data)
    }

    /// Wie `refine`, aber der Prompt kommt Wort für Wort (`onText` = bisheriger Text).
    static func refineStream(_ text: String, previous: String? = nil, rid: String, next: Bool = false,
                             onText: @escaping @MainActor (String) -> Void) async throws -> RefineResult {
        guard URL(string: AppSettings.serverURL) != nil, !AppSettings.token.isEmpty else { throw SaySoError.notConfigured }
        var body = ["text": text, "rid": rid]
        if let previous { body["previous"] = previous }
        if next { body["mode"] = "next" }
        do {
            let p = try await Bridge.stream(base: AppSettings.serverURL, token: AppSettings.token, body: body, onText: onText)
            return RefineResult(id: p.id, prompt: p.prompt, chatName: p.chatName)
        } catch let e as Bridge.ServerError {
            throw SaySoError.server(e.errorDescription ?? "Fehler am PC")
        }
    }

    /// Abgebrochen: der PC verwirft das Ergebnis und löscht jede Spur.
    static func cancel(rid: String) async {
        _ = try? await send("cancel", body: ["rid": rid])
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
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespaces), forKey: "serverURL")
            Bridge.shareServer(url: serverURL, token: token)
        }
    }

    /// Wie lange das Mikrofon nach der letzten Nutzung bereit bleibt (0 = bis zum Ausschalten).
    static var keepMicMinutes: Int {
        get { UserDefaults.standard.object(forKey: "keepMicMinutes") as? Int ?? 0 }  // 0 = bis ich es ausschalte
        set { UserDefaults.standard.set(newValue, forKey: "keepMicMinutes") }
    }

    static var token: String {
        get { Keychain.read("token") ?? "" }
        set {
            Keychain.write("token", newValue.trimmingCharacters(in: .whitespacesAndNewlines))
            Bridge.shareServer(url: serverURL, token: token)
        }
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

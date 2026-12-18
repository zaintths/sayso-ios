import Foundation

/// Verbindung zwischen der App (hält das Mikrofon, formuliert) und der Tastatur (fügt den Prompt ein):
/// eine kleine Statusdatei in der gemeinsamen App Group + Darwin-Benachrichtigungen als "Klingel".
enum Bridge {
    static let group = "group.io.github.zaintths.sayso"
    static let recordURL = URL(string: "sayso://record")!

    enum Signal: String {
        case toggle = "io.github.zaintths.sayso.toggle"   // Tastatur → App: Aufnahme starten/stoppen
        case ping = "io.github.zaintths.sayso.ping"       // Tastatur → App: bist du bereit?
        case pong = "io.github.zaintths.sayso.pong"       // App → Tastatur: ja, Mikro läuft
        case changed = "io.github.zaintths.sayso.changed" // App → Tastatur: neuer Status in state.json
        case cancel = "io.github.zaintths.sayso.cancel"   // Tastatur → App: Aufnahme/Verarbeitung verwerfen
    }

    struct State: Codable, Equatable {
        enum Phase: String, Codable { case idle, recording, processing, done, failed }
        var phase: Phase = .idle
        var text = ""
        var id = ""
        var updated = Date.distantPast
        var replaces: String?   // bei "Ändern": der alte Prompt, den die Tastatur ersetzen soll
        var chatName: String?   // Chat, dem der PC den Prompt zugeordnet hat
        var stream: String?     // beim Formulieren: der bisher geschriebene Prompt (wird live eingefügt)
        var run: String?        // Kennung des Formulier-Laufs (verbindet Live-Text und Ergebnis)
    }

    private static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("state.json")
    }

    static func read() -> State {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return state
    }

    static func write(_ phase: State.Phase, text: String = "", id: String = "", replaces: String? = nil,
                      chatName: String? = nil, stream: String? = nil, run: String? = nil) {
        let state = State(phase: phase, text: text, id: id, updated: Date(), replaces: replaces, chatName: chatName,
                          stream: stream, run: run)
        if let url = fileURL, let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: .atomic)
        }
        post(.changed)
    }

    // Fremde Apps können Darwin-Nachrichten und sayso://-Links auslösen, aber nicht in die App Group schreiben.
    // Die Tastatur hinterlegt deshalb vor jedem Start/Stopp einen frischen Auftrag; die App handelt nur darauf.
    private static var requestURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("request")
    }

    // MARK: Chats (die Tastatur fragt den PC direkt; Adresse + Token legt die App hier ab)

    struct Chat: Decodable, Identifiable, Hashable { let id: String; let name: String }
    struct Chats: Decodable { let chats: [Chat]; let active: String }

    private static var shared: UserDefaults? { UserDefaults(suiteName: group) }

    static func shareServer(url: String, token: String) {
        shared?.set(url, forKey: "serverURL")
        shared?.set(token, forKey: "token")
    }

    /// Liste der Chats; mit `select` wird vorher der aktive Chat gesetzt ("" = keiner).
    static func chats(select id: String? = nil) async throws -> Chats {
        let data = try await call(id == nil ? "chats" : "chat", body: id.map { ["id": $0] }, timeout: 8)
        return try JSONDecoder().decode(Chats.self, from: data)
    }

    struct Prompt: Decodable { let id: String; let prompt: String; let chatName: String? }

    /// "Nächster Schritt": der PC leitet aus dem Kontext des Chats den nächsten Prompt ab (ohne Diktat).
    static func nextStep(chat: String?, rid: String, onText: @escaping @MainActor (String) -> Void) async throws -> Prompt {
        guard let d = shared, let base = d.string(forKey: "serverURL"),
              let token = d.string(forKey: "token"), !token.isEmpty else { throw URLError(.userAuthenticationRequired) }
        var body = ["mode": "next", "text": "", "rid": rid]
        if let chat, !chat.isEmpty { body["chat"] = chat }
        return try await stream(base: base, token: token, body: body, onText: onText)
    }

    /// /refine mit Live-Text: `onText` bekommt laufend den bisher geschriebenen Prompt, am Ende kommt das Ergebnis.
    static func stream(base: String, token: String, body: [String: String],
                       onText: @escaping @MainActor (String) -> Void) async throws -> Prompt {
        guard let url = URL(string: base)?.appendingPathComponent("refine") else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: 150)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload = body
        payload["stream"] = "true"
        req.httpBody = try JSONEncoder().encode(payload)
        let (bytes, response) = try await URLSession.shared.bytes(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        var text = ""
        for try await line in bytes.lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let message = obj["error"] as? String { throw ServerError(errorDescription: message) }
            if let delta = obj["delta"] as? String {
                text += delta
                let shown = String(text.drop { $0.isWhitespace })
                if !shown.isEmpty { await onText(shown) }
            } else if obj["done"] != nil {
                return try JSONDecoder().decode(Prompt.self, from: data)
            }
        }
        throw ServerError(errorDescription: code == 200 ? "Verbindung zum PC abgebrochen." : "PC antwortet mit \(code).")
    }

    /// Abgebrochen: der PC verwirft das Ergebnis und löscht jede Spur.
    static func cancel(rid: String) async {
        _ = try? await call("cancel", body: ["rid": rid], timeout: 8)
    }

    struct ServerError: LocalizedError { let errorDescription: String? }

    private static func call(_ path: String, body: [String: String]?, timeout: TimeInterval) async throws -> Data {
        guard let d = shared, let base = URL(string: d.string(forKey: "serverURL") ?? ""),
              let token = d.string(forKey: "token"), !token.isEmpty else { throw URLError(.userAuthenticationRequired) }
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        req.setValue(token, forHTTPHeaderField: "X-Token")
        if let body {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            let message = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
            throw ServerError(errorDescription: message ?? "PC antwortet mit \(code).")
        }
        return data
    }

    private static var editURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appendingPathComponent("edit.txt")
    }

    /// Tastatur: die nächste Aufnahme ist ein Änderungswunsch für diesen Prompt (nil = neuer Prompt).
    static func setEditTarget(_ prompt: String?) {
        guard let url = editURL else { return }
        if let prompt { try? Data(prompt.utf8).write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
    }

    /// App: Änderungsziel abholen (wird dabei gelöscht; älter als 2 Minuten zählt nicht).
    static func takeEditTarget() -> String? {
        guard let url = editURL,
              let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: url)
        return Date().timeIntervalSince(date) < 120 && !text.isEmpty ? text : nil
    }

    static func authorize() {
        if let url = requestURL { try? Data(UUID().uuidString.utf8).write(to: url, options: .atomic) }
    }

    /// true, wenn die Tastatur in den letzten Sekunden einen Auftrag hinterlegt hat (wird dabei verbraucht).
    static func consumeAuthorization(maxAge: TimeInterval = 10) -> Bool {
        guard let url = requestURL,
              let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        else { return false }
        try? FileManager.default.removeItem(at: url)
        return Date().timeIntervalSince(date) < maxAge
    }

    static func post(_ signal: Signal) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(signal.rawValue as CFString), nil, nil, true)
    }

    // Darwin-Benachrichtigungen haben keinen Kontext: Handler pro Name in einer Tabelle, Aufruf auf dem Main-Thread.
    private static var handlers: [String: @MainActor () -> Void] = [:]
    private static let token = NSObject()

    static func observe(_ signal: Signal, _ handler: @escaping @MainActor () -> Void) {
        let name = signal.rawValue
        let isNew = handlers[name] == nil
        handlers[name] = handler
        guard isNew else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(token).toOpaque(),
            { _, _, cfName, _, _ in
                guard let raw = cfName?.rawValue else { return }
                let name = raw as String
                DispatchQueue.main.async { MainActor.assumeIsolated { Bridge.handlers[name]?() } }
            },
            name as CFString, nil, .deliverImmediately)
    }
}

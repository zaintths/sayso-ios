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
    }

    struct State: Codable, Equatable {
        enum Phase: String, Codable { case idle, recording, processing, done, failed }
        var phase: Phase = .idle
        var text = ""
        var id = ""
        var updated = Date.distantPast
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

    static func write(_ phase: State.Phase, text: String = "", id: String = "") {
        let state = State(phase: phase, text: text, id: id, updated: Date())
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

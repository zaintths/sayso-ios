import SwiftUI
import UIKit

/// SaySo-Tastatur: Mikro antippen → reden → nochmal antippen → der fertige Prompt landet im Textfeld.
/// Das Mikrofon selbst hält die SaySo-App (Tastaturen dürfen unter iOS nicht aufnehmen).
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.insert = { [weak self] text in self?.textDocumentProxy.insertText(text) }
        model.deleteBackward = { [weak self] in self?.textDocumentProxy.deleteBackward() }
        model.contextBefore = { [weak self] in self?.textDocumentProxy.documentContextBeforeInput ?? "" }
        model.contextAfter = { [weak self] in self?.textDocumentProxy.documentContextAfterInput ?? "" }
        model.adjustCursor = { [weak self] n in self?.textDocumentProxy.adjustTextPosition(byCharacterOffset: n) }
        model.autoCapitalize = { [weak self] in
            guard let type = self?.textDocumentProxy.autocapitalizationType else { return true }
            return type != UITextAutocapitalizationType.none
        }
        model.nextKeyboard = { [weak self] in self?.advanceToNextInputMode() }
        model.openApp = { [weak self] in self?.openContainingApp(Bridge.recordURL) }

        let host = UIHostingController(rootView: RootKeyboardView(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let height = view.heightAnchor.constraint(equalToConstant: 270)
        height.priority = .defaultHigh
        height.isActive = true
        host.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Zeichen pro Zeile im Textfeld darüber (geschätzt: Feldbreite ≈ Tastaturbreite − Ränder, ~8,5 pt je Zeichen)
        model.lineChars = max(18, Int((view.bounds.width - 60) / 8.5))
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateAppearance()
        model.appeared(fullAccess: hasFullAccess)
        model.typer.textChanged()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        updateAppearance()
        model.typer.textChanged()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        updateAppearance()
    }

    /// Hell/Dunkel wie Apples Tastatur: das Textfeld kann es vorgeben, sonst gilt der Systemmodus.
    private func updateAppearance() {
        let appearance = textDocumentProxy.keyboardAppearance ?? .default
        let dark = appearance == .dark || (appearance != .light && traitCollection.userInterfaceStyle == .dark)
        if model.dark != dark { model.dark = dark }
    }

    /// Tastaturen dürfen offiziell keine App öffnen; über die Responder-Kette erreicht man aber UIApplication.
    private func openContainingApp(_ url: URL) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if let app = current as? UIApplication, app.responds(to: selector) {
                typealias OpenFn = @convention(c) (AnyObject, Selector, NSURL, NSDictionary, AnyObject?) -> Void
                let open = unsafeBitCast(app.method(for: selector), to: OpenFn.self)
                open(app, selector, url as NSURL, NSDictionary(), nil)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}

@MainActor
final class KeyboardModel: ObservableObject {
    @Published var phase: Bridge.State.Phase = .idle
    @Published var line = "Mikro antippen und reden."
    @Published var fullAccess = true

    var insert: (String) -> Void = { _ in }
    var deleteBackward: () -> Void = {}
    var contextBefore: () -> String = { "" }
    var contextAfter: () -> String = { "" }
    var adjustCursor: (Int) -> Void = { _ in }
    var lineChars = 40
    var autoCapitalize: () -> Bool = { true }
    var nextKeyboard: () -> Void = {}
    var openApp: () -> Void = {}

    private var waitingForPong = false
    @Published var chatName = ""
    @Published var chats: [Bridge.Chat] = []
    @Published var showChats = false
    @Published var activeChat = ""
    @Published var dark = false             // wie die Systemtastatur im aktuellen Textfeld
    lazy var typer = Typer(model: self)
    /// Tipp-Ansicht (normale Buchstaben-Tastatur mit Mikro-Taste) statt der SaySo-Ansicht.
    @Published var typing = UserDefaults.standard.bool(forKey: "typing") {
        didSet { UserDefaults.standard.set(typing, forKey: "typing") }
    }
    private var nextRID: String?            // laufender "Nächster Schritt" (direkt vom PC, ohne App)
    private var nextTask: Task<Void, Never>?
    private var cancelledAt = Date.distantPast
    // Live-Einfügen: welcher Lauf gerade geschrieben wird und was davon schon im Textfeld steht.
    // Gespeichert, damit eine neu geladene Tastatur nichts doppelt einfügt.
    private var streamRun: String {
        get { UserDefaults.standard.string(forKey: "streamRun") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "streamRun") }
    }
    private var streamed: String {
        get { UserDefaults.standard.string(forKey: "streamed") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "streamed") }
    }
    @Published var lastPrompt = UserDefaults.standard.string(forKey: "lastPrompt") ?? "" {
        didSet { UserDefaults.standard.set(lastPrompt, forKey: "lastPrompt") }
    }
    private var lastInserted: String {
        get { UserDefaults.standard.string(forKey: "lastInserted") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "lastInserted") }
    }

    init() {
        Bridge.observe(.changed) { [weak self] in self?.refresh() }
        Bridge.observe(.pong) { [weak self] in
            guard let self, self.waitingForPong else { return }
            self.waitingForPong = false
            Bridge.authorize()
            Bridge.post(.toggle)
        }
    }

    func appeared(fullAccess: Bool) {
        self.fullAccess = fullAccess
        refresh()
        if fullAccess { loadChats() }
    }

    // MARK: Chat wählen

    func loadChats(select id: String? = nil) {
        Task {
            do {
                let r = try await Bridge.chats(select: id)
                chats = r.chats
                activeChat = r.active
                chatName = r.chats.first { $0.id == r.active }?.name ?? ""
                if id != nil { showChats = false }
            } catch {
                if showChats { line = "PC nicht erreichbar – Tailscale an?" }
            }
        }
    }

    func chatTapped() {
        showChats.toggle()
        if showChats { loadChats() }
    }

    func micTapped() {
        guard fullAccess else { return }
        if phase == .recording {
            Bridge.authorize()
            Bridge.post(.toggle)
            return
        }
        Bridge.setEditTarget(nil)
        startRecording()
    }

    /// Mikro-Taste in der Tipp-Ansicht: zur SaySo-Ansicht wechseln und gleich aufnehmen.
    func micFromTyping() {
        typing = false
        micTapped()
    }

    /// X: laufende Aufnahme oder Verarbeitung verwerfen. Nichts wird eingefügt oder gespeichert.
    func cancelTapped() {
        if let rid = nextRID {
            nextRID = nil
            nextTask?.cancel()
            Task { await Bridge.cancel(rid: rid) }
        } else {
            Bridge.setEditTarget(nil)
            Bridge.authorize()
            Bridge.post(.cancel)
        }
        waitingForPong = false
        removeStreamed()
        cancelledAt = Date()
        phase = .idle
        line = "Abgebrochen."
    }

    /// Ohne Diktat: der PC schlägt den nächsten sinnvollen Prompt für den gewählten Chat vor.
    func nextTapped() {
        guard fullAccess, phase == .idle, !chatName.isEmpty else { return }
        let rid = UUID().uuidString
        nextRID = rid
        phase = .processing
        line = "Überlege den nächsten Schritt für „\(chatName)“ …"
        nextTask = Task {
            do {
                let r = try await Bridge.nextStep(chat: activeChat, rid: rid) { [weak self] text in
                    guard let self, self.nextRID == rid else { return }
                    self.applyStream(run: rid, text: text, replaces: nil)
                    self.line = "Schreibe …"
                }
                guard nextRID == rid else { return }      // abgebrochen
                nextRID = nil
                if streamRun == rid { reconcile(to: r.prompt) } else { insert(r.prompt) }
                streamRun = ""
                streamed = ""
                lastPrompt = r.prompt
                if let name = r.chatName, !name.isEmpty { chatName = name }
                phase = .idle
                line = "Eingefügt. Prüfen und senden – oder „Ändern“."
            } catch {
                guard nextRID == rid else { return }
                nextRID = nil
                removeStreamed()
                phase = .idle
                line = error.localizedDescription
            }
        }
    }

    /// Den zuletzt eingefügten Prompt per Sprache ändern lassen ("nein, ich meinte ...").
    func editTapped() {
        guard fullAccess, !lastPrompt.isEmpty, phase == .idle else { return }
        Bridge.setEditTarget(lastPrompt)
        startRecording()
    }

    private func startRecording() {
        // Läuft das Mikro in der App schon? Dann direkt starten, sonst App kurz öffnen.
        waitingForPong = true
        line = "Verbinde …"
        Bridge.post(.ping)
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            guard self.waitingForPong else { return }
            self.waitingForPong = false
            self.line = "SaySo öffnet sich – danach oben links ◀ zurück und reden."
            Bridge.authorize()
            self.openApp()
        }
    }

    /// Neuer Live-Text: bei einem neuen Lauf ggf. erst den alten Prompt entfernen ("Ändern"), dann angleichen.
    private func applyStream(run: String, text: String, replaces: String?) {
        if run != streamRun {
            streamRun = run
            streamed = ""
            if let old = replaces, !old.isEmpty { removeBeforeCursor(old) }
        }
        reconcile(to: text)
    }

    /// Textfeld vom bisher eingefügten auf `target` bringen: gemeinsamen Anfang behalten, Rest ersetzen.
    private func reconcile(to target: String) {
        let have = Array(streamed), want = Array(target)
        var common = 0
        while common < have.count, common < want.count, have[common] == want[common] { common += 1 }
        for _ in 0..<(have.count - common) { deleteBackward() }
        if common < want.count { insert(String(want[common...])) }
        streamed = target
    }

    private func removeStreamed() {
        guard !streamRun.isEmpty else { return }
        if !streamed.isEmpty { removeBeforeCursor(streamed) }
        streamRun = ""
        streamed = ""
    }

    /// Text nur löschen, wenn er noch direkt vor dem Cursor steht.
    private func removeBeforeCursor(_ text: String) {
        let before = contextBefore()
        guard !before.isEmpty, text.hasSuffix(before) || before.hasSuffix(text) else { return }
        for _ in 0..<text.count { deleteBackward() }
    }

    // MARK: Cursor wie Apples Trackpad-Modus: Leertaste gedrückt halten, dann ziehen

    /// Während der Trackpad-Modus läuft, sind alle Tastenbeschriftungen leer und nichts anderes löst aus.
    @Published var trackpad = false
    private var padStart: CGPoint?
    private var padLast = CGPoint.zero
    private var padRest = CGSize.zero
    private var holdTask: Task<Void, Never>?
    private let haptic = UIImpactFeedbackGenerator(style: .light)
    private let charStep: CGFloat = 9        // Fingerweg je Zeichen (langsam)
    private let lineStep: CGFloat = 20       // Fingerweg je Zeile

    func spaceMoved(to p: CGPoint) {
        guard let start = padStart else {
            padStart = p
            padLast = p
            padRest = .zero
            haptic.prepare()
            holdTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))     // wie Apple: kurz halten, dann Trackpad
                guard let self, !Task.isCancelled, self.padStart != nil else { return }
                self.trackpad = true
                self.haptic.impactOccurred()
            }
            return
        }
        guard trackpad else {
            if hypot(p.x - start.x, p.y - start.y) > 24 { holdTask?.cancel() }   // weggewischt: nur Leerzeichen
            padLast = p
            return
        }
        let dx = p.x - padLast.x, dy = p.y - padLast.y
        padLast = p
        // Langsam = zeichengenau, schnell = weiter (wie Apples Trackpad).
        let speed = abs(dx)
        padRest.width += dx * (speed > 14 ? 2.4 : speed > 6 ? 1.6 : 1)
        padRest.height += dy
        let chars = Int(padRest.width / charStep)
        padRest.width -= CGFloat(chars) * charStep
        let lines = Int(padRest.height / lineStep)
        padRest.height -= CGFloat(lines) * lineStep
        guard chars != 0 || lines != 0 else { return }

        // Zeilenwechsel aus dem Text um den Cursor berechnen (die Tastatur kennt nur Zeichen-Verschiebungen).
        var before = contextBefore(), after = contextAfter()
        shift(&before, &after, by: chars)
        var offset = chars
        for _ in 0..<abs(lines) {
            let d = lines < 0 ? lineUp(before) : lineDown(before, after)
            guard d != 0 else { break }
            shift(&before, &after, by: d)
            offset += d
        }
        if offset != 0 { adjustCursor(offset) }
    }

    func spaceReleased(tap: () -> Void) {
        holdTask?.cancel()
        holdTask = nil
        if padStart != nil, !trackpad { tap() }
        if trackpad {
            trackpad = false
            typer.textChanged()
        }
        padStart = nil
    }

    /// Cursor gedanklich verschieben (Text links/rechts davon anpassen), ohne das Textfeld anzufassen.
    private func shift(_ before: inout String, _ after: inout String, by n: Int) {
        if n < 0 {
            let k = min(-n, before.count)
            after = String(before.suffix(k)) + after
            before = String(before.dropLast(k))
        } else if n > 0 {
            let k = min(n, after.count)
            before += String(after.prefix(k))
            after = String(after.dropFirst(k))
        }
    }

    /// Eine Zeile nach oben: im selben Absatz eine Zeilenbreite zurück, sonst in die letzte Zeile des Absatzes davor
    /// an dieselbe Spalte. Lange Absätze bricht das Textfeld selbst um; dafür gilt die geschätzte Zeilenbreite.
    private func lineUp(_ before: String) -> Int {
        let w = lineChars
        let start = before.lastIndex(of: "\n").map { before.index(after: $0) } ?? before.startIndex
        let col = before.distance(from: start, to: before.endIndex)
        if col >= w { return -w }
        guard start > before.startIndex else { return 0 }               // schon in der ersten Zeile
        let prev = before[..<before.index(before: start)]
        let prevStart = prev.lastIndex(of: "\n").map { prev.index(after: $0) } ?? prev.startIndex
        let prevLen = prev.distance(from: prevStart, to: prev.endIndex)
        let lastRow = prevLen == 0 ? 0 : (prevLen - 1) / w * w
        let target = min(lastRow + col, prevLen)
        return -(col + 1 + prevLen - target)
    }

    /// Eine Zeile nach unten (Gegenstück zu `lineUp`).
    private func lineDown(_ before: String, _ after: String) -> Int {
        let w = lineChars
        let col = before.lastIndex(of: "\n").map { before.distance(from: before.index(after: $0), to: before.endIndex) }
            ?? before.count
        let newline = after.firstIndex(of: "\n")
        let rest = newline.map { after.distance(from: after.startIndex, to: $0) } ?? after.count
        if col / w < (col + rest) / w { return min(w, rest) }          // weitere Zeile im selben Absatz
        guard let newline else { return rest }                          // letzte Zeile: ans Ende
        let next = after[after.index(after: newline)...]
        let nextLen = next.firstIndex(of: "\n").map { next.distance(from: next.startIndex, to: $0) } ?? next.count
        return rest + 1 + min(col % w, nextLen)
    }

    private func refresh() {
        guard nextRID == nil else { return }      // "Nächster Schritt" läuft gerade in der Tastatur selbst
        guard fullAccess else {
            line = "Bitte „Vollen Zugriff“ erlauben: Einstellungen → SaySo → Tastaturen."
            return
        }
        let state = Bridge.read()
        phase = state.phase
        switch state.phase {
        case .idle:
            removeStreamed()                      // abgebrochen: halb geschriebenen Prompt wieder entfernen
            line = "Mikro antippen und reden."
        case .recording:
            line = state.text.isEmpty ? "Ich höre zu …" : String(state.text.suffix(1500))
        case .processing:
            if let run = state.run, let text = state.stream, !text.isEmpty, Date().timeIntervalSince(state.updated) < 60 {
                applyStream(run: run, text: text, replaces: state.replaces)
                line = "Schreibe …"
            } else {
                line = "Formuliere den Prompt …"
            }
        case .failed:
            removeStreamed()
            line = state.text
        case .done where state.run != nil && state.run == streamRun:
            // Live eingefügt: nur noch auf die Endfassung angleichen (meist nichts zu tun).
            if state.id != lastInserted {
                lastInserted = state.id
                reconcile(to: state.text)
                lastPrompt = state.text
                if let name = state.chatName { chatName = name }
                line = state.replaces == nil ? "Eingefügt. Prüfen und senden – oder „Ändern“." : "Geändert. Prüfen und senden."
            }
            streamRun = ""
            streamed = ""
            phase = .idle
        case .done:
            // Jeden fertigen Prompt genau einmal einfügen, und nur frische (nicht alte vom Vortag).
            if abs(state.updated.timeIntervalSince(cancelledAt)) < 3 {
                lastInserted = state.id          // kam genau beim Abbrechen an: verwerfen
            }
            if state.id != lastInserted, Date().timeIntervalSince(state.updated) < 120 {
                lastInserted = state.id
                if let old = state.replaces, !old.isEmpty {
                    // Alten Prompt entfernen, sofern er noch direkt vor dem Cursor steht.
                    let before = contextBefore()
                    if !before.isEmpty, old.hasSuffix(before) || before.hasSuffix(old) {
                        for _ in 0..<old.count { deleteBackward() }
                    }
                }
                insert(state.text)
                lastPrompt = state.text
                if let name = state.chatName { chatName = name }
                line = state.replaces == nil ? "Eingefügt. Prüfen und senden – oder „Ändern“." : "Geändert. Prüfen und senden."
            } else {
                line = "Mikro antippen und reden."
            }
            phase = .idle
        }
    }
}

/// Wählt zwischen SaySo-Ansicht (Mikro) und Tipp-Ansicht (normale Buchstaben mit Mikro-Taste).
struct RootKeyboardView: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        Group {
            if model.typing { TypingView(model: model, typer: model.typer) } else { KeyboardView(model: model) }
        }
        .environment(\.colorScheme, model.dark ? .dark : .light)
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button(action: model.chatTapped) {
                    Label(model.chatName.isEmpty ? "Kein Chat" : model.chatName, systemImage: "bubble.left.and.text.bubble.right")
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .keyFace(radius: 14)
                }
                .foregroundStyle(ink)
                .disabled(!model.fullAccess)
                .allowsHitTesting(!model.trackpad)
                .accessibilityLabel("Aktiver Chat: \(model.chatName.isEmpty ? "keiner" : model.chatName). Wechseln")
                Spacer()
            }
            if model.showChats {
                ScrollView {
                    VStack(spacing: 6) {
                        chatRow(id: "", name: "Kein Chat")
                        ForEach(model.chats) { chatRow(id: $0.id, name: $0.name) }
                        Text("Neuen Chat anlegen: im Diktat „neuer Chat …“ sagen.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else {
            transcript

            // Mikro exakt mittig; links und rechts gleich breite Spalten, Knöpfe dicht am Mikro.
            HStack(spacing: 0) {
                HStack { Spacer(minLength: 0); leftAction }.padding(.trailing, 10).frame(maxWidth: .infinity)
                micButton
                HStack { rightAction; Spacer(minLength: 0) }.padding(.leading, 10).frame(maxWidth: .infinity)
            }
            .frame(height: 84)
            .opacity(model.trackpad ? 0.3 : 1)
            .allowsHitTesting(!model.trackpad)
            }

            HStack(spacing: 8) {
                key(systemImage: "globe", label: "Nächste Tastatur", action: model.nextKeyboard)
                key(text: "ABC", label: "Zum Tippen wechseln") { model.typing = true }
                    .frame(maxWidth: 64)
                SpaceKey(model: model, font: .body) { model.insert(" ") }
                key(systemImage: "delete.left", label: "Löschen", action: model.deleteBackward)
                key(systemImage: "return", label: "Zeilenumbruch") { model.insert("\n") }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var busy: Bool { model.phase == .recording || model.phase == .processing }
    private var ink: Color { model.trackpad ? .clear : .primary }

    /// Drei Zeilen Platz für Status und Mitschrift; lange Diktate laufen mit (immer das Ende sichtbar).
    /// Feste Höhe, damit Mikro und Tastatur nie springen.
    private var transcript: some View {
        let live = model.phase == .recording && model.line != "Ich höre zu …"
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                Text(model.line)
                    .font(.footnote)
                    .foregroundStyle(model.phase == .failed ? Color.red : live ? Color.primary : Color.secondary)
                    .multilineTextAlignment(live ? .leading : .center)
                    .frame(maxWidth: .infinity, minHeight: 54, alignment: live ? .bottomLeading : .center)
                    .id("line")
            }
            .frame(height: 54)
            .scrollDisabled(!live)
            .onChange(of: model.line) { proxy.scrollTo("line", anchor: .bottom) }
            .onAppear { proxy.scrollTo("line", anchor: .bottom) }
        }
        .accessibilityElement(children: .combine)
    }

    /// Der einzige Farbakzent: immer rot, nur das Symbol zeigt den Zustand.
    private var micButton: some View {
        Button(action: model.micTapped) {
            ZStack {
                Circle()
                    .fill(Color(.systemRed))
                    .frame(width: 84, height: 84)
                if model.phase == .processing {
                    ProgressView().tint(.white).scaleEffect(1.4)
                } else {
                    Image(systemName: model.phase == .recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .disabled(model.phase == .processing || !model.fullAccess)
        .accessibilityLabel(model.phase == .recording ? "Aufnahme beenden" : "Aufnahme starten")
    }

    /// Links direkt neben dem Mikro: während Aufnahme/Verarbeitung ✕, sonst „Ändern“ für den letzten Prompt.
    @ViewBuilder private var leftAction: some View {
        if busy {
            Button(action: model.cancelTapped) {
                Image(systemName: "xmark")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 52, height: 52)
                    .keyFace(radius: 26)
            }
            .foregroundStyle(.primary)
            .accessibilityLabel("Abbrechen, nichts einfügen")
        } else if !model.lastPrompt.isEmpty {
            Button(action: model.editTapped) {
                sideLabel("Ändern", systemImage: "waveform.badge.mic")
            }
            .foregroundStyle(.primary)
            .accessibilityLabel("Prompt per Sprache ändern")
        }
    }

    /// Rechts direkt neben dem Mikro: „Nächster Schritt“ für den gewählten Chat.
    @ViewBuilder private var rightAction: some View {
        if !busy, model.fullAccess, !model.chatName.isEmpty {
            Button(action: model.nextTapped) {
                sideLabel("Nächster\nSchritt", systemImage: "arrow.forward.circle")
            }
            .foregroundStyle(.primary)
            .accessibilityLabel("Nächsten Schritt für \(model.chatName) vorschlagen lassen, ohne zu diktieren")
        }
    }

    private func sideLabel(_ text: String, systemImage: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: systemImage).font(.system(size: 18, weight: .regular))
            Text(text).font(.caption.weight(.medium)).multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.8)
        }
        .frame(width: 84, height: 60)
        .keyFace()
    }

    private func chatRow(id: String, name: String) -> some View {
        let selected = (id.isEmpty && model.chatName.isEmpty) || model.chats.first { $0.id == id }?.name == model.chatName && !id.isEmpty
        return Button { model.loadChats(select: id) } label: {
            HStack {
                Text(name)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
            .padding(.horizontal, 14).frame(minHeight: 38)
            .keyFace()
        }
        .foregroundStyle(.primary)
    }

    func key(systemImage: String? = nil, text: String? = nil, label: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let systemImage { Image(systemName: systemImage) } else { Text(text ?? "") }
            }
            .font(.body)
            .frame(maxWidth: text == nil ? 56 : .infinity, minHeight: 42)
            .keyFace()
        }
        .foregroundStyle(ink)
        .allowsHitTesting(!model.trackpad)
        .accessibilityLabel(label)
    }
}

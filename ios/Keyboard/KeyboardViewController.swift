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
        model.nextKeyboard = { [weak self] in self?.advanceToNextInputMode() }
        model.openApp = { [weak self] in self?.openContainingApp(Bridge.recordURL) }

        let host = UIHostingController(rootView: KeyboardView(model: model))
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
        let height = view.heightAnchor.constraint(equalToConstant: 250)
        height.priority = .defaultHigh
        height.isActive = true
        host.didMove(toParent: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.appeared(fullAccess: hasFullAccess)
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
    var nextKeyboard: () -> Void = {}
    var openApp: () -> Void = {}

    private var waitingForPong = false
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
    }

    func micTapped() {
        guard fullAccess else { return }
        if phase == .recording {
            Bridge.authorize()
            Bridge.post(.toggle)
            return
        }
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

    private func refresh() {
        guard fullAccess else {
            line = "Bitte „Vollen Zugriff“ erlauben: Einstellungen → SaySo → Tastaturen."
            return
        }
        let state = Bridge.read()
        phase = state.phase
        switch state.phase {
        case .idle:
            line = "Mikro antippen und reden."
        case .recording:
            line = state.text.isEmpty ? "Ich höre zu …" : "… " + String(state.text.suffix(90))
        case .processing:
            line = "Formuliere den Prompt …"
        case .failed:
            line = state.text
        case .done:
            // Jeden fertigen Prompt genau einmal einfügen, und nur frische (nicht alte vom Vortag).
            if state.id != lastInserted, Date().timeIntervalSince(state.updated) < 120 {
                lastInserted = state.id
                insert(state.text)
                line = "Eingefügt. Prüfen und senden."
            } else {
                line = "Mikro antippen und reden."
            }
            phase = .idle
        }
    }
}

struct KeyboardView: View {
    @ObservedObject var model: KeyboardModel

    var body: some View {
        VStack(spacing: 12) {
            Text(model.line)
                .font(.footnote)
                .foregroundStyle(model.phase == .failed ? Color.red : Color.secondary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 36)

            Button(action: model.micTapped) {
                ZStack {
                    Circle()
                        .fill(model.phase == .recording ? Color.red : Color.accentColor)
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

            HStack(spacing: 8) {
                key(systemImage: "globe", label: "Nächste Tastatur", action: model.nextKeyboard)
                key(text: "Leerzeichen", label: "Leerzeichen") { model.insert(" ") }
                key(systemImage: "delete.left", label: "Löschen", action: model.deleteBackward)
                key(systemImage: "return", label: "Zeilenumbruch") { model.insert("\n") }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func key(systemImage: String? = nil, text: String? = nil, label: String,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let systemImage { Image(systemName: systemImage) } else { Text(text ?? "") }
            }
            .font(.body)
            .frame(maxWidth: text == nil ? 56 : .infinity, minHeight: 42)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
        }
        .foregroundStyle(.primary)
        .accessibilityLabel(label)
    }
}

import SwiftUI
import UIKit

/// Tipp-Ansicht: normale deutsche Tastatur (QWERTZ, Umlaute, Zahlen/Zeichen, Vorschläge) mit Mikro-Taste.
/// So bleibt SaySo die ganze Zeit aktiv: tippen wie gewohnt, Mikro drücken zum Diktieren.
@MainActor
final class Typer: ObservableObject {
    enum Layer { case letters, numbers, symbols }
    enum Shift { case off, once, locked }

    @Published var layer = Layer.letters
    @Published var shift = Shift.once
    @Published var suggestions: [String] = []

    private unowned let model: KeyboardModel
    private let checker = UITextChecker()
    private var lastShiftTap = Date.distantPast
    private var lastSpace = Date.distantPast

    init(model: KeyboardModel) { self.model = model }

    var upper: Bool { shift != .off }

    func tap(_ key: String) {
        model.insert(upper && layer == .letters ? key.uppercased() : key)
        if shift == .once { shift = .off }
        if layer != .letters, key == "'" { layer = .letters }
        textChanged()
    }

    func space() {
        // Zweimal Leertaste = Punkt + Leerzeichen (wie bei Apple).
        let before = model.contextBefore()
        if Date().timeIntervalSince(lastSpace) < 0.4, before.hasSuffix(" "),
           let prev = before.dropLast().last, prev.isLetter || prev.isNumber {
            model.deleteBackward()
            model.insert(". ")
            lastSpace = .distantPast
        } else {
            model.insert(" ")
            lastSpace = Date()
        }
        if layer != .letters { layer = .letters }
        textChanged()
    }

    func delete() {
        model.deleteBackward()
        textChanged()
    }

    func returnKey() {
        model.insert("\n")
        textChanged()
    }

    func shiftTapped() {
        let now = Date()
        if now.timeIntervalSince(lastShiftTap) < 0.35 {
            shift = .locked
        } else {
            shift = shift == .off ? .once : .off
        }
        lastShiftTap = now
    }

    /// Nach jeder Änderung: Großschreibung am Satzanfang und Wortvorschläge neu bestimmen.
    func textChanged() {
        let before = model.contextBefore()
        if shift != .locked, layer == .letters {
            let trimmed = before.trimmingCharacters(in: .whitespaces)
            let sentenceStart = trimmed.isEmpty || (before.hasSuffix(" ") && ".!?\n".contains(trimmed.last!))
                || before.hasSuffix("\n")
            shift = model.autoCapitalize() && sentenceStart ? .once : .off
        }
        suggestions = suggest(for: currentWord(before))
    }

    func choose(_ word: String) {
        let current = currentWord(model.contextBefore())
        for _ in current { model.deleteBackward() }
        model.insert(word + " ")
        textChanged()
    }

    private func currentWord(_ before: String) -> String {
        String(before.reversed().prefix { $0.isLetter || $0 == "-" }.reversed())
    }

    private func suggest(for word: String) -> [String] {
        guard !word.isEmpty else { return [] }
        let range = NSRange(location: 0, length: (word as NSString).length)
        var out: [String] = []
        let misspelled = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: "de_DE")
        if misspelled.location != NSNotFound {
            out += checker.guesses(forWordRange: range, in: word, language: "de_DE") ?? []
        }
        out += checker.completions(forPartialWordRange: range, in: word, language: "de_DE") ?? []
        let capitalized = word.first?.isUppercase == true
        var seen = Set<String>()
        let fixed = out.map { (w: String) -> String in capitalized ? String(w.prefix(1)).uppercased() + String(w.dropFirst()) : w }
            .filter { $0 != word && seen.insert($0.lowercased()).inserted }
        return Array(fixed.prefix(2))
    }
}

struct TypingView: View {
    @ObservedObject var model: KeyboardModel
    @ObservedObject var typer: Typer

    private let letters = [
        ["q", "w", "e", "r", "t", "z", "u", "i", "o", "p", "ü"],
        ["a", "s", "d", "f", "g", "h", "j", "k", "l", "ö", "ä"],
        ["y", "x", "c", "v", "b", "n", "m"],
    ]
    private let numbers = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "€", "&", "@", "\""],
        [".", ",", "?", "!", "'"],
    ]
    private let symbols = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "$", "£", "§", "•"],
        [".", ",", "?", "!", "'"],
    ]

    var body: some View {
        let rows = typer.layer == .letters ? letters : typer.layer == .numbers ? numbers : symbols
        VStack(spacing: 11) {
            topBar
            row(rows[0])
            row(rows[1])
            HStack(spacing: 6) {
                if typer.layer == .letters {
                    special(systemImage: typer.shift == .locked ? "capslock.fill" : typer.upper ? "shift.fill" : "shift",
                            label: "Umschalt", action: typer.shiftTapped)
                } else {
                    special(text: typer.layer == .numbers ? "#+=" : "123", label: "Weitere Zeichen") {
                        typer.layer = typer.layer == .numbers ? .symbols : .numbers
                    }
                }
                Spacer(minLength: 2)
                row(rows[2])
                Spacer(minLength: 2)
                DeleteKey(hidden: model.trackpad, action: typer.delete)
            }
            HStack(spacing: 6) {
                special(text: typer.layer == .letters ? "123" : "ABC", label: "Zahlen und Buchstaben wechseln") {
                    typer.layer = typer.layer == .letters ? .numbers : .letters
                }
                special(systemImage: "globe", label: "Nächste Tastatur", action: model.nextKeyboard)
                SpaceKey(model: model, font: .callout, tap: typer.space)
                special(systemImage: "return", label: "Zeilenumbruch", action: typer.returnKey)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 7)
    }

    private var ink: Color { model.trackpad ? .clear : .primary }

    /// Oben: Chat, zwei Wortvorschläge, Mikro (wechselt zur SaySo-Ansicht und nimmt gleich auf).
    private var topBar: some View {
        HStack(spacing: 6) {
            Button { model.typing = false } label: {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .frame(width: 40, height: 34)
            }
            .foregroundStyle(model.trackpad ? .clear : .secondary)
            .accessibilityLabel("SaySo-Ansicht mit Chat-Auswahl")
            ForEach(typer.suggestions, id: \.self) { word in
                Button { typer.choose(word) } label: {
                    Text(word).lineLimit(1).frame(maxWidth: .infinity, minHeight: 34)
                }
                .foregroundStyle(ink)
            }
            if typer.suggestions.isEmpty { Spacer() }
            Button(action: model.micFromTyping) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 58, height: 34)
                    .background(Color(.systemRed), in: Capsule())
            }
            .disabled(!model.fullAccess)
            .opacity(model.trackpad ? 0.3 : 1)
            .accessibilityLabel("Diktieren mit SaySo")
        }
        .frame(height: 36)
        .allowsHitTesting(!model.trackpad)
    }

    private func row(_ keys: [String]) -> some View {
        HStack(spacing: 6) {
            ForEach(keys, id: \.self) { k in
                Button { typer.tap(k) } label: {
                    Text(typer.upper && typer.layer == .letters ? k.uppercased() : k)
                        .font(.title3)
                        .frame(maxWidth: .infinity, minHeight: 42)
                        .keyFace()
                }
                .foregroundStyle(ink)
            }
        }
        .allowsHitTesting(!model.trackpad)
    }

    private func special(systemImage: String? = nil, text: String? = nil, label: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let systemImage { Image(systemName: systemImage) } else { Text(text ?? "").font(.callout) }
            }
            .frame(width: 44, height: 42)
            .keyFace()
        }
        .foregroundStyle(ink)
        .allowsHitTesting(!model.trackpad)
        .accessibilityLabel(label)
    }
}

/// Leertaste wie bei Apple: antippen = Leerzeichen; gedrückt halten (Haptik), dann ziehen = Cursor bewegen –
/// links/rechts zeichenweise, hoch/runter zeilenweise. Solange der Finger liegt, löst keine andere Taste aus.
struct SpaceKey: View {
    @ObservedObject var model: KeyboardModel
    var font: Font = .callout
    let tap: () -> Void

    var body: some View {
        Text(model.trackpad ? " " : "Leerzeichen")
            .font(font)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, minHeight: 42)
            .keyFace()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { model.spaceMoved(to: $0.location) }
                .onEnded { _ in model.spaceReleased(tap: tap) })
            .accessibilityElement()
            .accessibilityLabel("Leerzeichen")
            .accessibilityHint("Gedrückt halten und ziehen bewegt den Cursor.")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
            .accessibilityAdjustableAction { direction in
                model.adjustCursor(direction == .increment ? 1 : -1)
            }
    }
}

/// Löschen: einmal tippen löscht ein Zeichen, gedrückt halten löscht fortlaufend.
private struct DeleteKey: View {
    var hidden = false
    let action: () -> Void
    @State private var repeater = Repeater()

    var body: some View {
        Image(systemName: "delete.left")
            .foregroundStyle(hidden ? .clear : .primary)
            .frame(width: 44, height: 42)
            .keyFace()
            .contentShape(Rectangle())
            .allowsHitTesting(!hidden)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in if !repeater.running { repeater.start(action) } }
                .onEnded { _ in repeater.stop() })
            .accessibilityElement()
            .accessibilityLabel("Löschen")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

@MainActor
private final class Repeater {
    private var timer: Timer?
    var running: Bool { timer != nil }

    func start(_ action: @escaping () -> Void) {
        action()
        timer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.timer != nil else { return }
                self.timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { _ in
                    MainActor.assumeIsolated { action() }
                }
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

// MARK: Aussehen der Apple-Systemtastatur

/// Tastenfarben der Apple-Tastatur (iOS 26). Dunkel am iPhone abgemessen: Buchstaben- und Sondertasten
/// sind gleich (rgb 66/66/67, kein Schatten). Hell: weiße Tasten mit feinem Schatten nach unten.
/// Den Hintergrund liefert iOS selbst (UIInputView im Tastatur-Stil), deshalb bleibt er durchsichtig.
private let keyFaceColor = Color(UIColor { $0.userInterfaceStyle == .dark
    ? UIColor(red: 66 / 255, green: 66 / 255, blue: 67 / 255, alpha: 1) : .white })
private let keyShadowColor = Color(UIColor { $0.userInterfaceStyle == .dark
    ? .clear : UIColor(white: 0, alpha: 0.25) })

extension View {
    /// Taste im Stil der Systemtastatur: gleiche Farbe, Eckenrundung (≈ 8,5 pt, kontinuierlich) und Schatten.
    func keyFace(radius: CGFloat = 8.5) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(keyFaceColor)
                .shadow(color: keyShadowColor, radius: 0, x: 0, y: 1)
        )
    }
}

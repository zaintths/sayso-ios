# Voice-Prompt

Diktierter Prompt → KI am PC versteht, was du meinst → sauberer Prompt in der Zwischenablage → im Chat einfügen.
Du bleibst die ganze Zeit in der Chat-App (Claude, ChatGPT/Codex, Gemini) und siehst den Chat.

```
iPhone (Kurzbefehl, Rückseite doppeltippen)
  └─ diktieren ─► PC über Tailscale :8765 /refine ─► claude / codex / gemini CLI (dein Abo)
  ◄─ sauberer Prompt ── anzeigen + korrigieren ── Zwischenablage ── /feedback (Lernbeispiel)
```

## PC-Server (Windows oder Mac)

```powershell
cd voice-prompt; .\start.ps1        # Mac: python3 server.py
```

- Läuft auf dem Rechner, auf dem Claude Code / Codex / Antigravity angemeldet sind; erreichbar über Tailscale.
- **Modell wählen:** in der iPhone-App (Einstellungen → Wer formuliert) oder im Desktop-Fenster.
  Angeboten wird nur, was am PC installiert ist (`claude`, `codex`, `agy models`). Die Wahl landet in `config.json`.
- `config.json` (lokal): `engine`, `models`, `efforts`, `token`. Standard: Claude Opus, Stufe Mittel.
- `profile.md` (lokal, Vorlage `profile.example.md`): wie du redest, Begriffe, die die Spracherkennung falsch schreibt.
- `data/chats/*.md` (lokal): ein Kontext pro Chat, **automatisch**. SaySo liest die lokal gespeicherten Chats von
  Claude Code, Codex und Antigravity (nur lesen) und nimmt den, der gerade auf dich wartet. Für neue Chats legt es
  selbst eine Datei an (Name = Chat-Titel, Projektordner unter `## Fest`). Beim Formulieren kommen Kontext-Datei und
  die letzten Nachrichten wörtlich mit, sodass „mach weiter“ oder „der Fehler“ konkret werden. Im Hintergrund wird die
  Datei nachgeführt, sobald im Chat etwas passiert ist. Ausnahmen: „neuer Chat X“, Chatname erwähnen, „kein Chat“,
  oder den Chat am Handy/PC von Hand wählen (gilt dann 30 Minuten vor der Automatik).
  Den Chat-Titel nennen reicht auch ungenau („Sprach-Prompt optimieren“ findet „Sprach-Prompt-Optimierer …“).
  Lange Agenten-Chats werden so weit zurückgelesen, bis deine letzten Nachrichten und die letzte Antwort dabei sind.
  Was beim Modell ankam, steht nach jeder Anfrage lokal in `data/letzte_anfrage.txt`.
- **Skills:** `skills.py` liest die installierten Skills (Claude Code inkl. Plugins, Codex, Antigravity, auch im
  Projektordner). Nennt das Diktat einen Skill („verwende an Lazy“, „mit dem Skill …“), bekommt der Formulierer die
  ähnlichst klingenden als Liste und schreibt den gemeinten mit exaktem Namen in den Prompt (`unlazy`).
- **Nächster Schritt:** `/refine` mit `"mode": "next"` (Diktat optional). Der PC liest Kontext-Datei und Verlauf des
  Chats, leitet den nächsten sinnvollen Schritt ab und schreibt ihn als vollen Prompt. Was nur du tun kannst
  (Zugänge, Zahlungen, Veröffentlichen), wird vorbereitet, nicht in deinem Namen freigegeben. Klappt auch per Diktat
  („schau, was als Nächstes schlau wäre“).
- **Abbrechen:** jede Anfrage trägt eine Kennung (`rid`); `/cancel` verwirft das Ergebnis und löscht jede Spur.
- `data/history.jsonl` (lokal): Diktate + deine Endfassung, die letzten gehen als Stil-Beispiele mit.
- Codex nimmt die CLI aus der Codex-Desktop-App, falls installiert (kennt neuere Modelle als die npm-CLI).

## Laptop / PC: SaySo Desktop (Windows + macOS)

**Download:** [Windows](https://github.com/zaintths/sayso-ios/releases/latest/download/SaySo-Windows.exe) ·
[Mac mit Apple-Chip](https://github.com/zaintths/sayso-ios/releases/latest/download/SaySo-Mac.zip) – kein Python nötig.

- Starten → beim ersten Mal Server-Adresse (`http://<Tailscale-IP des PCs>:8765`) und Token aus `config.json` eingeben,
  dann „Mit dem Computer starten?“ bestätigen.
- **Strg+Shift+Leertaste** (Mac: ⌘+Shift+Leertaste) im Chat-Fenster → SaySo-Fenster, Windows-Spracheingabe startet
  von selbst (Mac: Diktiertaste). Reden oder Stichworte tippen.
- **Strg+Enter** → Prompt formulieren. **Enter** → einfügen, wo du warst. **Strg+E** → per Sprache ändern.
  **Strg+N** → nächster Schritt für den gewählten Chat (ohne Diktat). **Esc** → abbrechen, nichts bleibt. Abgeschickt wird nie.
- Chat und Modell oben im Fenster wählbar. Nochmal auf SaySo doppelklicken holt das Fenster nach vorne.
- Windows: SmartScreen „Weitere Informationen → Trotzdem ausführen“ (App ist nicht signiert).
- Mac: SaySo nach „Programme“ ziehen; beim ersten Öffnen Systemeinstellungen → Datenschutz & Sicherheit → „Dennoch öffnen“;
  danach unter Bedienungshilfen und Eingabeüberwachung SaySo erlauben (sonst kein Kürzel, kein Einfügen).
- Python-Variante statt Download: `pip install pynput` und `python desktop/sayso_desktop.py --install`.
- Gebaut von GitHub Actions (`sayso-desktop.yml`) bei jeder Änderung in `desktop/`.

## iPhone-App „SaySo“ (ios/)

Eigene Tastatur: im Chat (z. B. Claude-App) auf SaySo wechseln, Mikro tippen, reden, nochmal tippen →
der Prompt steht im Eingabefeld. „Ändern“ = per Sprache nachbessern. Chip oben links = aktiver Chat.
✕ neben dem Mikro = Aufnahme/Verarbeitung verwerfen. „Nächster Schritt“ = Prompt für den gewählten Chat ohne Diktat.
„ABC“ = normale Tipp-Tastatur (QWERTZ, Umlaute, Vorschläge); die Mikro-Taste oben startet von dort sofort das Diktat.
Leertaste gedrückt halten (kurzes Tippen im Finger), dann ziehen = Cursor bewegen wie bei Apple: links/rechts
zeichenweise, hoch/runter zeilenweise. Die Mitschrift oben zeigt drei Zeilen und läuft beim Diktieren mit.

- Einrichten: App öffnen → Einstellungen (Server-Adresse, Token, Modell) → Mikro erlauben →
  Einstellungen → Allgemein → Tastatur → Tastaturen → Tastatur hinzufügen → SaySo → Vollen Zugriff erlauben.
- Code: `ios/` (SwiftUI, Live Activity, Tastatur-Erweiterung), Projekt per XcodeGen (`ios/project.yml`).
- Build: GitHub Actions → `sayso-check.yml` (kompiliert) und `sayso-testflight.yml` (von Hand starten).

## iPhone-Kurzbefehl ohne App (Alternative, ca. 5 Minuten)

Kurzbefehle-App → **+** → Name „Prompt“. Aktionen in dieser Reihenfolge:

1. **Text diktieren**: Sprache Deutsch, *Zuhören beenden* → **Beim Tippen** (damit Denkpausen nicht abbrechen).
2. **Inhalte von URL abrufen**
   - URL: `http://<Tailscale-IP-des-PCs>:8765/refine`
   - Methode **POST**, Header: `X-Token` = Token aus `config.json`
   - Anforderungstext **JSON**: Feld `text` (Text) = *Diktierter Text*
   - optional Feld `engine` = `codex` oder `gemini` (sonst gilt `config.json`)
3. **Wörterbuchwert abrufen**: Wert für `prompt` in *Inhalte von URL*
4. **Wörterbuchwert abrufen**: Wert für `id` in *Inhalte von URL* (die erste URL-Aktion wählen)
5. **Nach Eingabe fragen**: Text, Frage „Passt?“, Standardantwort = *Wörterbuchwert* (prompt),
   *Mehrere Zeilen* an. Hier kannst du noch korrigieren.
6. **In Zwischenablage kopieren**: *Angegebene Eingabe*
7. **Inhalte von URL abrufen**
   - URL: `http://<Tailscale-IP-des-PCs>:8765/feedback`, POST, gleicher Header
   - JSON: `id` = *Wörterbuchwert* (id), `final` = *Angegebene Eingabe*

Auslöser: Einstellungen → Bedienungshilfen → Tippen → **Auf Rückseite tippen** → Doppeltippen → „Prompt“.
(iPhone 15 Pro: alternativ der Action Button.)

Ablauf im Chat: Rückseite doppeltippen → sprechen → tippen zum Beenden → Prompt prüfen → OK →
ins Chatfeld tippen → Einfügen → Senden.

### Variante „Zwischenablage“ (wenn du beim Reden im Chat scrollen willst)

Falls das Diktat-Fenster des Kurzbefehls beim Scrollen abbricht:
mit dem Mikro der Chat-App bzw. der Tastatur diktieren (Chat bleibt frei scrollbar) → Text markieren →
**Ausschneiden** → Rückseite doppeltippen → prüfen → OK → Einfügen → Senden.

Im Kurzbefehl dafür nur Schritt 1 ersetzen: **Zwischenablage abrufen** statt *Text diktieren*,
und in Schritt 2 `text` = *Zwischenablage*. Rest bleibt gleich.

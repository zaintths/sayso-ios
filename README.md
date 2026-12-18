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
- `data/chats/*.md` (lokal): ein Kontext pro Chat. „neuer Chat X“ im Diktat legt einen an, den Namen erwähnen wechselt,
  „kein Chat“ = einmal ohne Kontext; sonst gilt der letzte. Abschnitt `## Fest` bleibt wörtlich erhalten
  (Projektordner, Repo …), der Rest wird nach jedem Prompt im Hintergrund nachgeführt. Fremde Themen landen nicht drin.
- `data/history.jsonl` (lokal): Diktate + deine Endfassung, die letzten gehen als Stil-Beispiele mit.
- Codex nimmt die CLI aus der Codex-Desktop-App, falls installiert (kennt neuere Modelle als die npm-CLI).

## Laptop / PC: SaySo Desktop (Windows + macOS)

```powershell
pip install pynput
python desktop/sayso_desktop.py --install     # Autostart einrichten und starten
```

- **Strg+Shift+Leertaste** (Mac: ⌘+Shift+Leertaste) im Chat-Fenster deiner Wahl → kleines SaySo-Fenster,
  Windows-Spracheingabe startet von selbst (Mac: Diktiertaste drücken). Reden oder Stichworte tippen.
- **Strg+Enter** (oder Kürzel nochmal) → Prompt wird formuliert. **Enter** → er wird dort eingefügt, wo du warst.
  **Strg+E** → per Sprache ändern, nur das Gesagte wird angepasst. Abgeschickt wird nie.
- Chat und Modell oben im Fenster wählbar. Läuft der Server auf demselben Rechner, braucht es keine Einrichtung;
  sonst fragt es beim ersten Start nach Adresse und Token (gespeichert in `~/.sayso/desktop.json`).
- Mac: beim ersten Kürzel Bedienungshilfen-Zugriff für Python/Terminal erlauben (sonst kein Kürzel, kein Einfügen).
- Entfernen: `python desktop/sayso_desktop.py --uninstall`.

## iPhone-App „SaySo“ (ios/)

Eigene Tastatur: im Chat (z. B. Claude-App) auf SaySo wechseln, Mikro tippen, reden, nochmal tippen →
der Prompt steht im Eingabefeld. „Ändern“ = per Sprache nachbessern. Chip oben links = aktiver Chat.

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

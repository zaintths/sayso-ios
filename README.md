# Voice-Prompt

Diktierter Prompt → KI am PC versteht, was du meinst → sauberer Prompt in der Zwischenablage → im Chat einfügen.
Du bleibst die ganze Zeit in der Chat-App (Claude, ChatGPT/Codex, Gemini) und siehst den Chat.

```
iPhone (Kurzbefehl, Rückseite doppeltippen)
  └─ diktieren ─► PC über Tailscale :8765 /refine ─► claude / codex / gemini CLI (dein Abo)
  ◄─ sauberer Prompt ── anzeigen + korrigieren ── Zwischenablage ── /feedback (Lernbeispiel)
```

## PC

```powershell
cd voice-prompt; .\start.ps1
```

- `config.json`: `engine` (Standard: `claude`), `models` und `efforts` je Engine
  (Standard: Claude Opus 5.5 / GPT-6.3-Astra mit Effort `medium`, Gemini 4 Neon Medium), `token`.
- `profile.md` (lokal, nicht im Repo; Vorlage: `profile.example.md`): wie du redest, Begriffe, die die Spracherkennung oft falsch schreibt. Frei editierbar.
- `data/history.jsonl`: alle Diktate + deine Endfassung. Die letzten 10 gehen als Beispiele mit,
  so lernt der Verbesserer deinen Stil. Was du im Kurzbefehl korrigierst, zählt am meisten.
- Gemini läuft über die Antigravity-CLI (`agy`, Modelle: `agy models`).
- Codex nimmt die CLI aus der Codex-Desktop-App, falls installiert (kennt neuere Modelle als die npm-CLI).

## iPhone-App „SaySo“ (ios/)

Rückseite doppeltippen = Aufnahme startet, du bleibst im Chat und scrollst. Nochmal doppeltippen
(oder in der Dynamic Island „Fertig“) = Stopp. Transkript auf dem iPhone → PC formuliert →
Prompt liegt in der Zwischenablage, die Dynamic Island zeigt „In der Zwischenablage – einfügen“.

- Code: `ios/` (SwiftUI + Live Activity + App Intent), Projekt per XcodeGen (`ios/project.yml`).
- Build: GitHub Actions → `sayso-check.yml` (kompiliert nur) und `sayso-testflight.yml` (von Hand starten).
- Bundle-IDs: `io.github.zaintths.sayso` und `io.github.zaintths.sayso.widget`.
- Einrichten am iPhone: App öffnen → Einstellungen (Token) → Berechtigungen erlauben →
  Kurzbefehle-App: neuer Kurzbefehl mit der Aktion „Prompt aufnehmen“ (SaySo) →
  Einstellungen → Bedienungshilfen → Tippen → Auf Rückseite tippen → Doppeltippen → diesen Kurzbefehl.
- Verlauf in der App: nach links wischen = „Passt“, antippen = korrigieren → beides wird Lernbeispiel.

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

## Phase 2 (noch nicht gebaut)
- Eigene iPhone-App: Aufnahme im Hintergrund mit Anzeige in der Dynamic Island, Chat frei scrollbar,
  Tippen auf die Island = fertig → Prompt landet in der Zwischenablage + Mitteilung.
- Ziel „PC-Session“: der Server tippt den Prompt direkt in Claude Code / Codex am PC und sendet ab.
- Eigene iOS-Tastatur, die den Prompt direkt ins Textfeld schreibt (ohne Einfügen).
- `profile.md` automatisch aus der History nachschärfen lassen.

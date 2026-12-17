"""Voice-Prompt: macht aus diktierten Sprach-Prompts saubere Prompts.

POST /refine   {"text": "...", "engine": "claude|codex|gemini" (optional)}  -> {"id", "prompt", "engine"}
POST /feedback {"id": "...", "final": "..."}                                 -> {"ok": true}
GET  /health
Alle Requests brauchen den Header X-Token (steht in config.json).
"""
import functools
import hmac
import json
import os
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)  # kein Konsolenfenster im Autostart

ROOT = Path(__file__).resolve().parent
DATA = ROOT / "data"
CONFIG_FILE = ROOT / "config.json"
PROFILE_FILE = ROOT / "profile.md"  # lokal; Vorlage: profile.example.md
if not PROFILE_FILE.exists():
    PROFILE_FILE = ROOT / "profile.example.md"
HISTORY_FILE = DATA / "history.jsonl"
MAX_BODY = 64 * 1024
MAX_EXAMPLES = 10
TIMEOUT_S = 120

DEFAULT_CONFIG = {
    "host": "tailscale",  # "tailscale" = eigene Tailscale-IP, sonst feste IP / 127.0.0.1
    "port": 8765,
    "engine": "claude",
    "models": {"claude": "opus", "codex": "gpt-6.3-astra", "gemini": "gemini-4-neon-medium"},
    "efforts": {"claude": "medium", "codex": "medium"},
}

SYSTEM_PROMPT = """Du bist ein Prompt-Architekt. Du bekommst die rohe Diktat-Abschrift eines gesprochenen Prompts
(Füllwörter, Versprecher, Selbstkorrekturen, halbe Sätze, Spracherkennungsfehler). Die Person schickt den Prompt
danach an eine starke KI (Claude, Codex, Gemini) – meist zum Programmieren, Gestalten oder Recherchieren.

Deine Aufgabe: verstehen, was die Person eigentlich erreichen will, und daraus einen deutlich STÄRKEREN Prompt
machen, als sie ihn selbst getippt hätte. Die Person liest ihn vor dem Absenden und streicht, was nicht passt –
lieber zu viel ausbauen als zu wenig.

So baust du aus:
- Ziel klar und ehrgeizig formulieren: nicht "mach es etwas besser", sondern konkret, was hervorragend wäre
  (z. B. "so, dass es sich wie eine polierte native App anfühlt", "auf dem Niveau der besten Lösungen in diesem Bereich").
- Das Gemeinte präzisieren: was genau zu tun ist, worauf zu achten ist, welche naheliegenden Teilaufgaben dazugehören.
- Sinnvolle Qualitätskriterien und Abnahme ergänzen (woran man merkt, dass es fertig und richtig ist: testen,
  prüfen, Randfälle, nichts Bestehendes kaputtmachen).
- Wo die Person vage ist, die wahrscheinlichste Absicht ausformulieren statt nachzufragen.
- Standard ist: direkt und nach bestem Können umsetzen. Die Empfänger-KI ist ein Experte – vertrau ihr.
  KEINE Freigabe-Schleifen einbauen ("gib mir zuerst deine Einschätzung", "schlag vor, bevor du umsetzt",
  "frag nach, bevor ..."), außer die Person sagt das selbst oder bittet ausdrücklich um Bewertung/Vorschlag.
- Struktur: ein klarer Satz zum Ziel, dann eine kurze Liste mit Anforderungen/Kriterien. Kein Roman.

Regeln:
- Gib NUR den fertigen Prompt aus. Keine Einleitung, keine Erklärung, keine Anführungszeichen, kein Codeblock.
- Beantworte oder erledige den Prompt NICHT. Du formulierst ihn nur.
- Alles, was die Person gesagt hat, bleibt drin: jede Anforderung, jeder Name, jede Zahl, jede Betonung.
- Nichts erfinden, was ihrer Absicht widerspricht, und keine Fakten erfinden (Dateinamen, Versionen, Zahlen).
- Selbstkorrekturen auflösen ("X, nein, Y" -> Y). Füllwörter und Meta-Kommentare zum Sprechen streichen.
- Offensichtliche Spracherkennungsfehler korrigieren (Fachbegriffe, Produktnamen aus dem Profil).
- Ich-Perspektive und Sprache der Person beibehalten (Deutsch bleibt Deutsch). Direkte, sachliche Sprache.
- Reine Rückfragen oder kurze Chat-Antworten (z. B. "ja, mach weiter", "danke") nur glätten, nicht aufblasen.
- Wirklich Unverständliches sinngemäß behalten und mit [unklar: ...] markieren.
"""

EDIT_PROMPT = """Du überarbeitest einen bereits formulierten Prompt. Du bekommst den bisherigen Prompt und einen
gesprochenen Änderungswunsch (rohe Diktat-Abschrift mit Füllwörtern und Versprechern).

- Ändere NUR die Teile, auf die sich der Wunsch bezieht; alles andere bleibt wörtlich gleich.
- "Nein, das meinte ich nicht, sondern ..." -> die betroffene Stelle ersetzen. "Und noch ..." -> ergänzen.
  "Lass ... weg" -> streichen. Neue Inhalte im selben ehrgeizigen, präzisen Stil wie der Rest formulieren.
- Gib NUR den vollständigen neuen Prompt aus, ohne Erklärung, Anführungszeichen oder Codeblock.
"""


def load_config():
    cfg = dict(DEFAULT_CONFIG)
    if CONFIG_FILE.exists():
        cfg.update(json.loads(CONFIG_FILE.read_text(encoding="utf-8")))
    if not cfg.get("token"):
        cfg["token"] = secrets.token_urlsafe(24)
        CONFIG_FILE.write_text(json.dumps(cfg, indent=2, ensure_ascii=False), encoding="utf-8")
        print(f"Neuer Token in {CONFIG_FILE} angelegt.")
    return cfg


def resolve_host(host):
    if host != "tailscale":
        return host
    for _ in range(30):  # beim Autostart ist Tailscale evtl. noch nicht oben
        try:
            ip = subprocess.run(["tailscale", "ip", "-4"], capture_output=True, text=True, timeout=10, creationflags=NO_WINDOW).stdout.strip()
            if ip:
                return ip.splitlines()[0]
        except (OSError, subprocess.SubprocessError):
            pass
        time.sleep(2)
    sys.exit("Tailscale-IP nicht gefunden. Läuft Tailscale?")


def load_history():
    """Merged refine- und feedback-Einträge pro id, älteste zuerst."""
    if not HISTORY_FILE.exists():
        return []
    entries = {}
    for line in HISTORY_FILE.read_text(encoding="utf-8").splitlines():
        try:
            rec = json.loads(line)
        except json.JSONDecodeError:
            continue
        entries.setdefault(rec["id"], {}).update(rec)
    return list(entries.values())


def append_history(rec):
    DATA.mkdir(exist_ok=True)
    with HISTORY_FILE.open("a", encoding="utf-8") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")


def build_system_prompt():
    parts = [SYSTEM_PROMPT]
    if PROFILE_FILE.exists():
        parts.append("## Profil der Person (wie sie redet, was sie meint)\n" + PROFILE_FILE.read_text(encoding="utf-8"))
    examples = [e for e in load_history() if e.get("final")][-MAX_EXAMPLES:]
    if examples:
        shots = []
        for e in examples:
            note = " (von der Person korrigiert)" if e["final"].strip() != e.get("prompt", "").strip() else ""
            shots.append(f"<diktat>{e['raw'][:1500]}</diktat>\n<prompt{note}>{e['final'][:1500]}</prompt>")
        parts.append("## Frühere Beispiele dieser Person (so will sie es haben)\n" + "\n\n".join(shots))
    return "\n\n".join(parts)


@functools.cache
def find_codex():
    # Die Codex-Desktop-App bringt meist eine neuere CLI mit als die installierte (kennt neuere Modelle).
    try:
        loc = subprocess.run(["powershell", "-NoProfile", "-Command", "(Get-AppxPackage OpenAI.Codex).InstallLocation"],
                             capture_output=True, text=True, timeout=20, creationflags=NO_WINDOW).stdout.strip()
        exe = Path(loc) / "app" / "resources" / "codex.exe"
        if loc and exe.exists():
            return str(exe)
    except (OSError, subprocess.TimeoutExpired):
        pass
    return shutil.which("codex")


def run_engine(engine, model, effort, system, text):
    def run(cmd, stdin, **kw):
        p = subprocess.run(cmd, input=stdin, creationflags=NO_WINDOW, capture_output=True, text=True, encoding="utf-8",
                           errors="replace", timeout=TIMEOUT_S, cwd=DATA, **kw)
        return p

    if engine == "claude":
        cmd = ["claude", "-p", "--setting-sources", "", "--strict-mcp-config", "--tools", "",
               "--no-session-persistence", "--system-prompt", system]
        if model:
            cmd += ["--model", model]
        if effort:
            cmd += ["--effort", effort]
        p = run(cmd, text)
        out = p.stdout
    elif engine == "codex":
        exe = find_codex()
        if not exe:
            raise RuntimeError("codex CLI nicht gefunden")
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "last.txt"
            cmd = [exe, "exec", "--ignore-user-config", "--ephemeral", "--skip-git-repo-check",
                   "-s", "read-only", "-o", str(out_file)]
            if model:
                cmd += ["-m", model]
            if effort:
                cmd += ["-c", f'model_reasoning_effort="{effort}"']
            p = run(cmd + ["-"], f"{system}\n\n<diktat>\n{text}\n</diktat>")
            out = out_file.read_text(encoding="utf-8") if out_file.exists() else ""
    elif engine in ("gemini", "antigravity"):
        # Gemini über die Antigravity-CLI (agy); Effort steckt im Modellnamen (z. B. gemini-4-neon-medium).
        exe = shutil.which("agy")
        if not exe:
            raise RuntimeError("Antigravity-CLI (agy) nicht gefunden")
        if exe.lower().endswith((".cmd", ".bat")):
            # Diktattext steht in argv: bei Batch-Wrappern wäre das Befehlsinjektion.
            raise RuntimeError("agy muss eine .exe sein, kein .cmd/.bat-Wrapper")
        cmd = [exe, "-p", f"{system}\n\n<diktat>\n{text}\n</diktat>", "--sandbox", "--mode", "plan",
               "--disable-slash-commands", "--print-timeout", f"{TIMEOUT_S - 10}s"]
        if model:
            cmd += ["--model", model]
        p = run(cmd, "")
        out = p.stdout
    else:
        raise ValueError(f"Unbekannte Engine: {engine}")

    out = out.strip()
    if p.returncode != 0 or not out:
        raise RuntimeError(f"{engine} fehlgeschlagen: {(p.stderr or p.stdout).strip()[-500:]}")
    return out


class Handler(BaseHTTPRequestHandler):
    cfg = {}

    def _send(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self):
        return hmac.compare_digest(self.headers.get("X-Token", ""), self.cfg["token"])

    def _body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0 or length > MAX_BODY:
            raise ValueError("Body fehlt oder ist zu groß")
        data = json.loads(self.rfile.read(length).decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("JSON-Objekt erwartet")
        return data

    def do_GET(self):
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"})
        if self.path == "/health":
            return self._send(200, {"ok": True, "engine": self.cfg["engine"]})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"})
        try:
            data = self._body()
        except (ValueError, UnicodeDecodeError) as e:
            return self._send(400, {"error": str(e)})

        if self.path == "/refine":
            text = str(data.get("text", "")).strip()
            previous = str(data.get("previous", "")).strip()
            engine = str(data.get("engine") or self.cfg["engine"]).lower()
            if not text:
                return self._send(400, {"error": "text fehlt"})
            try:
                if previous:
                    system, payload = EDIT_PROMPT, f"<bisheriger_prompt>\n{previous}\n</bisheriger_prompt>\n<änderungswunsch>\n{text}\n</änderungswunsch>"
                else:
                    system, payload = build_system_prompt(), text
                prompt = run_engine(engine, self.cfg["models"].get(engine, ""), self.cfg.get("efforts", {}).get(engine, ""),
                                    system, payload)
            except (RuntimeError, ValueError, OSError, subprocess.TimeoutExpired) as e:
                return self._send(502, {"error": str(e)})
            rec = {"id": uuid.uuid4().hex[:12], "ts": time.time(), "engine": engine, "raw": text, "prompt": prompt}
            if previous:
                rec["previous"] = previous
            append_history(rec)
            return self._send(200, {"id": rec["id"], "prompt": prompt, "engine": engine})

        if self.path == "/feedback":
            rid, final = str(data.get("id", "")), str(data.get("final", "")).strip()
            if not rid or not final:
                return self._send(400, {"error": "id und final nötig"})
            append_history({"id": rid, "final": final})
            return self._send(200, {"ok": True})

        self._send(404, {"error": "not found"})

    def log_message(self, fmt, *args):
        print(time.strftime("%H:%M:%S"), self.address_string(), fmt % args)


def main():
    DATA.mkdir(exist_ok=True)
    if sys.stdout is None:  # pythonw (Autostart): Ausgaben in eine Log-Datei
        sys.stdout = sys.stderr = open(DATA / "server.log", "a", encoding="utf-8", buffering=1)
    cfg = load_config()
    Handler.cfg = cfg
    host = resolve_host(cfg["host"])
    srv = ThreadingHTTPServer((host, int(cfg["port"])), Handler)
    print(f"Voice-Prompt läuft auf http://{host}:{cfg['port']}  (Engine: {cfg['engine']})")
    srv.serve_forever()


if __name__ == "__main__":
    main()

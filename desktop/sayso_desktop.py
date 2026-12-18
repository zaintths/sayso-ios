"""SaySo Desktop – diktieren am PC/Laptop (Windows + macOS).

Tastenkürzel → kleines Fenster, die Spracheingabe des Systems startet (Windows: Win+H, Mac: Diktierfunktion)
→ reden → Strg+Enter: der PC-Server formuliert den Prompt → prüfen, per Sprache ändern (Strg+E)
→ Enter: Prompt wird in das Programm eingefügt, in dem du vorher warst. Abgeschickt wird nie etwas.

Start:      SaySo.exe / SaySo.app (Download) oder python sayso_desktop.py  (Autostart: --install / --uninstall)
Benötigt:   nur für die Python-Variante: pip install pynput
Einstellung: ~/.sayso/desktop.json  {"server": "http://<Tailscale-IP>:8765", "token": "...", "hotkey": "..."}
"""
import hmac
import json
import os
import platform
import queue
import secrets
import socket
import subprocess
import sys
import threading
import time
import tkinter as tk
import urllib.error
import urllib.request
from pathlib import Path
from tkinter import messagebox, simpledialog, ttk

from pynput import keyboard

MAC = platform.system() == "Darwin"
WIN = platform.system() == "Windows"
CONF_DIR = Path.home() / ".sayso"
CONF_FILE = CONF_DIR / "desktop.json"
SERVER_CONF = Path(__file__).resolve().parent.parent / "config.json"   # wenn der Server auf diesem Rechner läuft
DEFAULT_HOTKEY = "<cmd>+<shift>+<space>" if MAC else "<ctrl>+<shift>+<space>"
NO_CHAT = "Kein Chat"
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)
FROZEN = getattr(sys, "frozen", False)        # heruntergeladene App statt Python-Skript
LOCK_PORT = 47651
WAKE_FILE = CONF_DIR / "wake"                  # Zufallscode je Start, damit nur ein zweiter SaySo-Start weckt


# ---------- Einstellungen ----------

def load_settings(root):
    s = json.loads(CONF_FILE.read_text(encoding="utf-8")) if CONF_FILE.exists() else {}
    if (not s.get("server") or not s.get("token")) and SERVER_CONF.exists():
        # Server läuft auf diesem Rechner: Adresse und Token von dort übernehmen.
        cfg = json.loads(SERVER_CONF.read_text(encoding="utf-8"))
        host = cfg.get("host", "tailscale")
        if host == "tailscale":
            host = tailscale_ip() or "127.0.0.1"
        s.setdefault("server", f"http://{host}:{cfg.get('port', 8765)}")
        s.setdefault("token", cfg.get("token", ""))
    if not s.get("server"):
        s["server"] = simpledialog.askstring("SaySo", "Server-Adresse (z. B. http://100.x.x.x:8765):", parent=root) or ""
    if not s.get("token"):
        s["token"] = simpledialog.askstring("SaySo", "Token (steht in config.json am PC):", parent=root, show="•") or ""
    s.setdefault("hotkey", DEFAULT_HOTKEY)
    if not s["server"] or not s["token"]:
        messagebox.showerror("SaySo", "Ohne Server-Adresse und Token geht es nicht.")
        sys.exit(1)
    CONF_DIR.mkdir(exist_ok=True)
    CONF_FILE.write_text(json.dumps(s, indent=2), encoding="utf-8")
    if not WIN:
        os.chmod(CONF_FILE, 0o600)
    return s


def tailscale_ip():
    for exe in ("tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"):
        try:
            out = subprocess.run([exe, "ip", "-4"], capture_output=True, text=True, timeout=10,
                                 creationflags=NO_WINDOW).stdout.strip()
            if out:
                return out.splitlines()[0]
        except (OSError, subprocess.SubprocessError):
            pass
    return ""


# ---------- Server ----------

class Api:
    def __init__(self, server, token):
        self.base, self.token = server.rstrip("/"), token

    def call(self, path, body=None, timeout=150):
        req = urllib.request.Request(self.base + path, headers={"X-Token": self.token})
        if body is not None:
            req.data = json.dumps(body).encode("utf-8")
            req.add_header("Content-Type", "application/json; charset=utf-8")
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            try:
                msg = json.loads(e.read().decode("utf-8")).get("error", "")
            except ValueError:
                msg = ""
            raise RuntimeError(msg or f"Server-Fehler {e.code}") from None
        except (urllib.error.URLError, TimeoutError, OSError):
            raise RuntimeError("PC-Server nicht erreichbar – läuft er, ist Tailscale an?") from None


    def stream(self, path, body, on_text, timeout=150):
        """Wie call, aber der Server schickt den Prompt Wort für Wort; on_text bekommt den bisherigen Text."""
        req = urllib.request.Request(self.base + path, headers={"X-Token": self.token},
                                     data=json.dumps({**body, "stream": True}).encode("utf-8"))
        req.add_header("Content-Type", "application/json; charset=utf-8")
        text = ""
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                for line in r:
                    try:
                        e = json.loads(line.decode("utf-8"))
                    except ValueError:
                        continue
                    if "error" in e:
                        raise RuntimeError(e["error"])
                    if "delta" in e:
                        text += e["delta"]
                        on_text(text.lstrip())
                    elif e.get("done"):
                        return e
        except urllib.error.HTTPError as e:
            try:
                msg = json.loads(e.read().decode("utf-8")).get("error", "")
            except ValueError:
                msg = ""
            raise RuntimeError(msg or f"Server-Fehler {e.code}") from None
        except (urllib.error.URLError, TimeoutError, OSError):
            raise RuntimeError("PC-Server nicht erreichbar – läuft er, ist Tailscale an?") from None
        raise RuntimeError("Verbindung zum PC abgebrochen.")


# ---------- Fokus & Einfügen (je Betriebssystem) ----------

class Focus:
    """Merkt sich das Programm, in dem du warst, und fügt dort später ein."""

    def __init__(self):
        self.prev = None
        self.keys = keyboard.Controller()

    def remember(self):
        if WIN:
            import ctypes
            self.prev = ctypes.windll.user32.GetForegroundWindow()
        elif MAC:
            self.prev = osa('tell application "System Events" to get name of first application process whose frontmost is true')

    def bring_up(self, root):
        root.deiconify()
        root.lift()
        root.attributes("-topmost", True)
        if WIN:
            import ctypes
            u = ctypes.windll.user32
            hwnd = int(root.wm_frame(), 16)
            u.keybd_event(0x12, 0, 0, 0)          # Alt kurz antippen: Windows erlaubt sonst keinen Fokuswechsel
            u.keybd_event(0x12, 0, 2, 0)
            u.SetForegroundWindow(hwnd)
        elif MAC:
            osa(f'tell application "System Events" to set frontmost of (first process whose unix id is {os.getpid()}) to true')
        root.focus_force()

    def start_dictation(self):
        if WIN:   # Windows-Spracheingabe
            with self.keys.pressed(keyboard.Key.cmd):
                self.keys.tap("h")

    def paste_back(self, root, text):
        old = None
        try:
            old = root.clipboard_get()
        except tk.TclError:
            pass
        root.clipboard_clear()
        root.clipboard_append(text)
        root.update()
        root.withdraw()
        if WIN and self.prev:
            import ctypes
            ctypes.windll.user32.SetForegroundWindow(self.prev)
        elif MAC and self.prev:
            osa(f'tell application "{self.prev}" to activate')
        time.sleep(0.25)
        with self.keys.pressed(keyboard.Key.cmd if MAC else keyboard.Key.ctrl):
            self.keys.tap("v")
        if old is not None:   # alte Zwischenablage zurück, nachdem das Ziel eingefügt hat
            root.after(1500, lambda: (root.clipboard_clear(), root.clipboard_append(old)))


def osa(script):
    try:
        return subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=5).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


# ---------- Fenster ----------

class App:
    def __init__(self):
        self.root = tk.Tk()
        self.root.withdraw()
        self.root.title("SaySo")
        self.settings = load_settings(self.root)
        self.api = Api(self.settings["server"], self.settings["token"])
        self.focus = Focus()
        self.events = queue.Queue()
        self.mode = "dictate"        # dictate → result → (change → result)
        self.pending = None          # Kennung der laufenden Anfrage (None = nichts unterwegs)
        self.previous = ""
        self.chats, self.engines = [], []
        self.build()
        self.root.protocol("WM_DELETE_WINDOW", self.cancel)
        self.root.after(100, self.pump)
        keyboard.GlobalHotKeys({self.settings["hotkey"]: lambda: self.events.put(("hotkey", None))}).start()

    def build(self):
        r = self.root
        r.resizable(True, True)
        pad = {"padx": 6, "pady": 4}
        top = ttk.Frame(r)
        top.pack(fill="x", **pad)
        ttk.Label(top, text="Chat").pack(side="left")
        self.chat_box = ttk.Combobox(top, state="readonly", width=18)
        self.chat_box.pack(side="left", padx=(4, 12))
        self.chat_box.bind("<<ComboboxSelected>>", lambda e: self.choose_chat())
        ttk.Label(top, text="KI").pack(side="left")
        self.engine_box = ttk.Combobox(top, state="readonly", width=11)
        self.model_box = ttk.Combobox(top, state="readonly", width=24)
        self.effort_box = ttk.Combobox(top, state="readonly", width=7)
        for b in (self.engine_box, self.model_box, self.effort_box):
            b.pack(side="left", padx=(4, 0))
        self.engine_box.bind("<<ComboboxSelected>>", lambda e: self.choose_model(engine_changed=True))
        self.model_box.bind("<<ComboboxSelected>>", lambda e: self.choose_model())
        self.effort_box.bind("<<ComboboxSelected>>", lambda e: self.choose_model())

        self.text = tk.Text(r, wrap="word", height=12, width=80, font=("Segoe UI" if WIN else "Helvetica", 12),
                            undo=True, relief="flat", padx=8, pady=8)
        self.text.pack(fill="both", expand=True, **pad)
        self.status = ttk.Label(r, text="", foreground="#666")
        self.status.pack(fill="x", padx=8)

        bar = ttk.Frame(r)
        bar.pack(fill="x", **pad)
        mod = "⌘" if MAC else "Strg"
        self.btn_refine = ttk.Button(bar, text=f"Formulieren ({mod}+Enter)", command=self.refine)
        self.btn_change = ttk.Button(bar, text=f"Ändern ({mod}+E)", command=self.change)
        self.btn_paste = ttk.Button(bar, text="Einfügen (Enter)", command=self.paste)
        self.btn_next = ttk.Button(bar, text=f"Nächster Schritt ({mod}+N)", command=lambda: self.refine(next_step=True))
        ttk.Button(bar, text="Abbrechen (Esc)", command=self.cancel).pack(side="right")
        for b in (self.btn_refine, self.btn_next, self.btn_change, self.btn_paste):
            b.pack(side="left", padx=(0, 6))

        m = "Command" if MAC else "Control"
        r.bind(f"<{m}-Return>", lambda e: (self.refine(), "break")[1])
        r.bind(f"<{m}-e>", lambda e: (self.change(), "break")[1])
        r.bind(f"<{m}-n>", lambda e: (self.refine(next_step=True), "break")[1])
        r.bind("<Escape>", lambda e: self.cancel())
        self.text.bind("<Return>", self.on_enter)

    # --- Ablauf

    def hotkey_label(self):
        k = self.settings["hotkey"]
        for a, b in (("<cmd>", "⌘" if MAC else "Win"), ("<ctrl>", "Strg"), ("<shift>", "Shift"),
                     ("<alt>", "Alt"), ("<space>", "Leertaste")):
            k = k.replace(a, b)
        return k

    def show(self):
        if self.root.state() == "normal" and self.mode in ("dictate", "change"):
            return self.refine()      # Kürzel nochmal = fertig mit Reden
        self.focus.remember()
        self.set_mode("dictate")
        self.text.delete("1.0", "end")
        w, h = 760, 380
        x = (self.root.winfo_screenwidth() - w) // 2
        self.root.geometry(f"{w}x{h}+{x}+120")
        self.focus.bring_up(self.root)
        self.text.focus_set()
        self.root.after(250, self.focus.start_dictation)
        self.say("Rede jetzt." + ("" if WIN else "  Diktierfunktion starten (🎤-Taste oder zweimal Fn).")
                 + f"  Nächstes Mal direkt im Chat: {self.hotkey_label()}")
        self.background(self.load_lists)

    def hide(self):
        self.root.withdraw()

    def cancel(self):
        """Alles verwerfen: laufende Anfrage abbrechen (der PC löscht jede Spur) und Fenster zu."""
        rid, self.pending = self.pending, None
        if rid:
            self.background(lambda: self.api.call("/cancel", {"rid": rid}, timeout=10))
        self.set_mode("dictate")
        self.hide()

    def set_mode(self, mode):
        self.mode = mode
        result = mode == "result"
        self.btn_paste.state(["!disabled"] if result else ["disabled"])
        self.btn_change.state(["!disabled"] if result else ["disabled"])
        self.btn_refine.state(["disabled"] if result else ["!disabled"])

    def on_enter(self, event):
        if self.mode == "result" and not (event.state & 0x1):   # Shift+Enter = Zeilenumbruch
            self.paste()
            return "break"
        return None

    def refine(self, next_step=False):
        if self.pending or (self.mode == "result" and not next_step):
            return
        raw = "" if self.mode == "result" else self.text.get("1.0", "end").strip()
        if not raw and not next_step:
            return self.say("Noch nichts gesagt.")
        rid = secrets.token_hex(8)
        body = {"text": raw, "rid": rid}
        if next_step:
            body["mode"] = "next"
            chat = next((c["id"] for c in self.chats if c["name"] == self.chat_box.get()), None)
            if chat:
                body["chat"] = chat
        elif self.mode == "change" and self.previous:
            body["previous"] = self.previous
        self.pending = rid
        self.spoken = self.text.get("1.0", "end").strip()   # bei Fehler wiederherstellen
        self.say("Überlege den nächsten Schritt …" if next_step else "Formuliere …")
        for b in (self.btn_refine, self.btn_next):
            b.state(["disabled"])

        def run():
            try:
                result = self.api.stream("/refine", body, lambda t: self.events.put(("live", (rid, t))))
                self.events.put(("result", (rid, result)))
            except RuntimeError as e:
                self.events.put(("failed", (rid, str(e))))
        threading.Thread(target=run, daemon=True).start()

    def change(self):
        if self.mode != "result":
            return
        self.previous = self.text.get("1.0", "end").strip()
        self.set_mode("change")
        self.text.delete("1.0", "end")
        self.text.focus_set()
        self.root.after(150, self.focus.start_dictation)
        self.say("Sag, was anders sein soll – dann " + ("⌘" if MAC else "Strg") + "+Enter.")

    def paste(self):
        prompt = self.text.get("1.0", "end").strip()
        if self.mode == "result" and prompt:
            self.focus.paste_back(self.root, prompt)

    # --- Chats & Modelle

    def load_lists(self):
        self.events.put(("chats", self.api.call("/chats", timeout=10)))
        self.events.put(("models", self.api.call("/models", timeout=90)))

    def choose_chat(self):
        name = self.chat_box.get()
        cid = next((c["id"] for c in self.chats if c["name"] == name), "")
        self.background(lambda: self.events.put(("chats", self.api.call("/chat", {"id": cid}, timeout=10))))

    def choose_model(self, engine_changed=False):
        eng = next((e for e in self.engines if e["name"] == self.engine_box.get()), None)
        if not eng:
            return
        model = eng["models"][0] if engine_changed else next(
            (m for m in eng["models"] if m["name"] == self.model_box.get()), eng["models"][0])
        body = {"engine": eng["id"], "model": model["id"], "effort": self.effort_box.get()}
        self.background(lambda: self.events.put(("models", self.api.call("/select", body, timeout=30))))

    def show_chats(self, data):
        self.chats = data["chats"]
        self.chat_box["values"] = [NO_CHAT] + [c["name"] for c in self.chats]
        self.chat_box.set(next((c["name"] for c in self.chats if c["id"] == data["active"]), NO_CHAT))

    def show_models(self, data):
        self.engines, cur = data["engines"], data["current"]
        eng = next((e for e in self.engines if e["id"] == cur["engine"]), None)
        self.engine_box["values"] = [e["name"] for e in self.engines]
        if not eng:
            return
        self.engine_box.set(eng["name"])
        self.model_box["values"] = [m["name"] for m in eng["models"]]
        model = next((m for m in eng["models"] if m["id"] == cur["model"]), None)
        self.model_box.set(model["name"] if model else cur["model"])
        efforts = model["efforts"] if model else []
        self.effort_box["values"] = efforts
        self.effort_box.set(cur["effort"] if efforts else "")
        self.effort_box.state(["!disabled" if efforts else "disabled"])

    # --- Hilfen

    def say(self, msg, error=False):
        self.status.config(text=msg, foreground="#b00020" if error else "#666")

    def background(self, fn):
        def run():
            try:
                fn()
            except RuntimeError as e:
                self.events.put(("error", str(e)))
        threading.Thread(target=run, daemon=True).start()

    def pump(self):
        try:
            while True:
                kind, data = self.events.get_nowait()
                if kind == "hotkey":
                    self.show()
                elif kind == "live":
                    rid, text = data
                    if rid == self.pending:        # Prompt erscheint, während er geschrieben wird
                        self.text.delete("1.0", "end")
                        self.text.insert("1.0", text)
                        self.text.see("end")
                elif kind in ("result", "failed"):
                    rid, data = data
                    if rid != self.pending:
                        continue                  # abgebrochen: Ergebnis verwerfen
                    self.pending = None
                    self.btn_next.state(["!disabled"])
                    if kind == "failed":
                        self.text.delete("1.0", "end")
                        self.text.insert("1.0", self.spoken)
                        self.say(data, error=True)
                        if self.mode != "result":
                            self.btn_refine.state(["!disabled"])
                        continue
                    self.text.delete("1.0", "end")
                    self.text.insert("1.0", data["prompt"])
                    self.set_mode("result")
                    chat = data.get("chatName") or NO_CHAT
                    self.say(f"Chat: {chat} · prüfen, dann Enter zum Einfügen – oder Ändern.")
                    if self.chats:
                        self.chat_box.set(chat)
                    self.text.focus_set()
                elif kind == "chats":
                    self.show_chats(data)
                elif kind == "models":
                    self.show_models(data)
                elif kind == "error":
                    self.say(data, error=True)
                    if self.mode != "result":
                        self.btn_refine.state(["!disabled"])
        except queue.Empty:
            pass
        self.root.after(100, self.pump)


# ---------- Autostart ----------

def launch_command():
    """Befehl, mit dem SaySo im Hintergrund startet – für die App und für das Skript."""
    if FROZEN:
        return [sys.executable, "--background"]
    py = Path(sys.executable)
    if WIN:
        py = py.with_name("pythonw.exe")
    return [str(py), str(Path(__file__).resolve()), "--background"]


def set_autostart(on):
    cmd = launch_command()
    if WIN:
        link = Path(os.environ["APPDATA"]) / "Microsoft/Windows/Start Menu/Programs/Startup/SaySo Desktop.lnk"
        if not on:
            return link.unlink(missing_ok=True)
        args = subprocess.list2cmdline(cmd[1:]).replace("'", "''")
        ps = (f"$s=(New-Object -ComObject WScript.Shell).CreateShortcut('{link}');"
              f"$s.TargetPath='{cmd[0]}';$s.Arguments='{args}';$s.WorkingDirectory='{Path(cmd[0]).parent}';$s.Save()")
        subprocess.run(["powershell", "-NoProfile", "-Command", ps], check=True, creationflags=NO_WINDOW)
    elif MAC:
        plist = Path.home() / "Library/LaunchAgents/io.github.zaintths.sayso.desktop.plist"
        if not on:
            plist.unlink(missing_ok=True)
            return
        plist.parent.mkdir(parents=True, exist_ok=True)
        items = "".join(f"<string>{c}</string>" for c in cmd)
        plist.write_text(f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>io.github.zaintths.sayso.desktop</string>
  <key>ProgramArguments</key><array>{items}</array>
  <key>RunAtLoad</key><true/>
</dict></plist>
""", encoding="utf-8")


def single_instance():
    """Läuft SaySo schon, holt ein zweiter Start nur dessen Fenster nach vorne (mit Zufallscode, nie dem Token)."""
    lock = socket.socket()
    try:
        lock.bind(("127.0.0.1", LOCK_PORT))
    except OSError:
        try:
            code = WAKE_FILE.read_text(encoding="utf-8").strip()
            with socket.create_connection(("127.0.0.1", LOCK_PORT), timeout=2) as c:
                c.sendall(code.encode("ascii"))
        except OSError:
            pass
        sys.exit(0)
    lock.listen()
    code = secrets.token_hex(16)
    CONF_DIR.mkdir(exist_ok=True)
    WAKE_FILE.write_text(code, encoding="utf-8")
    if not WIN:
        os.chmod(WAKE_FILE, 0o600)
    return lock, code.encode("ascii")


def main():
    if "--install" in sys.argv or "--uninstall" in sys.argv:
        on = "--install" in sys.argv
        set_autostart(on)
        if on:
            subprocess.Popen(launch_command(), creationflags=NO_WINDOW)
        return print("Autostart " + ("eingerichtet, SaySo läuft." if on else "entfernt."))
    lock, wake_code = single_instance()
    app = App()

    def wake():   # nur ein zweiter SaySo-Start (kennt den Code) darf das Fenster holen, keine Webseite
        while True:
            conn = lock.accept()[0]
            try:
                conn.settimeout(2)
                got = conn.recv(512)
            except OSError:
                got = b""
            finally:
                conn.close()
            if hmac.compare_digest(got, wake_code):
                app.events.put(("hotkey", None))
    threading.Thread(target=wake, daemon=True).start()

    if "autostart" not in app.settings:
        app.settings["autostart"] = messagebox.askyesno(
            "SaySo", "SaySo mit dem Computer starten?\n(Kürzel: " + app.hotkey_label() + ")")
        try:
            set_autostart(app.settings["autostart"])
        except (OSError, subprocess.SubprocessError) as e:
            messagebox.showwarning("SaySo", f"Autostart ging nicht: {e}")
        CONF_FILE.write_text(json.dumps(app.settings, indent=2), encoding="utf-8")
    if "--background" not in sys.argv:
        app.events.put(("hotkey", None))      # von Hand gestartet: Fenster zeigen
    app.root.mainloop()


if __name__ == "__main__":
    main()

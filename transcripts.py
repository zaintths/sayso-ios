"""Liest die lokal gespeicherten Chats von Claude Code, Codex und Antigravity – nur lesen, nie schreiben.

SaySo nutzt das, um zu wissen, in welchem Chat du gerade bist und was dort zuletzt passiert ist.
"""
import json
import re
import sqlite3
import time
from pathlib import Path

HOME = Path.home()
CLAUDE_DIR = HOME / ".claude" / "projects"
CODEX_DIR = HOME / ".codex" / "sessions"
AGY_DIR = HOME / ".gemini" / "antigravity"
TAIL_BYTES = 2_000_000           # große Chat-Dateien nur von hinten lesen
SYSTEM_TAGS = re.compile(r"<(system-reminder|command-[a-z]+|local-command-[a-z]+)>.*?</\1>", re.S)
CODEX_SKIP = ("<environment_context", "<user_instructions", "# AGENTS.md", "<permissions", "<turn_aborted")


def _norm(text):
    return re.sub(r"\s+", " ", text).strip().lower()


def _tail_lines(path):
    with open(path, "rb") as f:
        f.seek(0, 2)
        size = f.tell()
        f.seek(max(0, size - TAIL_BYTES))
        data = f.read()
    lines = data.split(b"\n")
    if size > TAIL_BYTES:
        lines = lines[1:]                       # erste Zeile ist angeschnitten
    for raw in lines:
        try:
            yield json.loads(raw)
        except ValueError:
            continue


# ---------- Chats finden ----------

def sessions(max_age_h=72):
    """Alle Chats der letzten Tage, neueste zuerst: {key, agent, path, cwd, title, mtime}."""
    cutoff, out = time.time() - max_age_h * 3600, []
    for p in CLAUDE_DIR.glob("*/*.jsonl"):
        m = p.stat().st_mtime
        if m > cutoff:
            out.append({"key": f"claude:{p.stem}", "agent": "claude", "path": str(p), "mtime": m})
    for p in CODEX_DIR.glob("*/*/*/rollout-*.jsonl"):
        m = p.stat().st_mtime
        if m <= cutoff:
            continue
        try:
            with open(p, encoding="utf-8") as f:
                meta = json.loads(f.readline()).get("payload", {})
        except (OSError, ValueError):
            continue
        src = meta.get("source")
        if isinstance(src, dict) or src == "exec" or meta.get("originator") == "codex_exec":
            continue                            # Hilfs-Agenten und reine Kommandozeilen-Aufrufe
        out.append({"key": f"codex:{p.stem[-36:]}", "agent": "codex", "path": str(p), "mtime": m,
                    "cwd": meta.get("cwd", "")})
    db = AGY_DIR / "conversation_summaries.db"
    if db.exists():
        try:
            con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=2)
            for cid, title, ws in con.execute("select conversation_id, title, workspace_uris from conversation_summaries"):
                p = AGY_DIR / "conversations" / f"{cid}.db"
                if p.exists() and p.stat().st_mtime > cutoff:
                    out.append({"key": f"agy:{cid}", "agent": "agy", "path": str(p), "mtime": p.stat().st_mtime,
                                "title": title})
            con.close()
        except sqlite3.Error:
            pass
    return sorted(out, key=lambda s: s["mtime"], reverse=True)


def find(key, max_age_h=24 * 30):
    return next((s for s in sessions(max_age_h) if s["key"] == key), None)


# ---------- Nachrichten lesen ----------

def messages(s):
    """-> (Liste [(rolle, text)], ob der Agent gerade fertig ist und auf dich wartet). rolle: 'ich' | 'ki'."""
    reader = {"claude": _claude, "codex": _codex, "agy": _agy}[s["agent"]]
    try:
        return reader(s)
    except (OSError, sqlite3.Error):
        return [], False


def _claude(s):
    out, last = [], ""
    for j in _tail_lines(s["path"]):
        if j.get("isSidechain") or j.get("isMeta"):
            continue
        t = j.get("type")
        if t == "ai-title":
            s["title"] = j.get("aiTitle", "")
        if j.get("cwd"):
            s["cwd"] = j["cwd"]
        content = (j.get("message") or {}).get("content")
        if t not in ("user", "assistant") or content is None:
            continue
        blocks = [{"type": "text", "text": content}] if isinstance(content, str) else content
        text = "\n".join(b.get("text", "") for b in blocks if b.get("type") == "text")
        if any(b.get("type") in ("tool_use", "tool_result") for b in blocks):
            last = "tool"
        text = SYSTEM_TAGS.sub("", text).strip()
        if text:
            out.append(("ich" if t == "user" else "ki", text))
            last = out[-1][0]
    return out, last == "ki"


def _codex(s):
    out, last = [], ""
    for j in _tail_lines(s["path"]):
        p = j.get("payload") or {}
        if j.get("type") != "response_item":
            continue
        if p.get("type") in ("function_call", "function_call_output", "custom_tool_call", "local_shell_call"):
            last = "tool"
        if p.get("type") != "message" or p.get("role") not in ("user", "assistant"):
            continue
        text = "\n".join(c.get("text", "") for c in p.get("content") or [] if isinstance(c, dict)).strip()
        if text and not text.startswith(CODEX_SKIP):
            out.append(("ich" if p["role"] == "user" else "ki", text))
            last = out[-1][0]
    return out, last == "ki"


def _agy(s):
    con = sqlite3.connect(f"file:{s['path']}?mode=ro", uri=True, timeout=2)
    rows = con.execute("select step_type, step_payload from steps order by idx desc limit 400").fetchall()
    con.close()
    out, last = [], ""
    for step_type, payload in reversed(rows):
        if step_type == 14:                     # deine Eingabe
            text = _proto_text(payload or b"", (19, 2))
            role = "ich"
        elif step_type == 15:                   # sichtbare Antwort des Agenten
            text = _proto_text(payload or b"", (20, 1))
            role = "ki"
        else:
            last = "tool"
            continue
        if text:
            out.append((role, text))
            last = role
        elif role == "ki":
            last = "tool"                       # Schritt ohne Text = Werkzeug-Aufruf
    return out, last == "ki"


def _proto_text(buf, want, path=()):
    """Holt aus Antigravitys Protobuf-Daten den Text an einem Feldpfad (ohne Schema)."""
    i = 0

    def varint(i):
        r = sh = 0
        while True:
            x = buf[i]
            i += 1
            r |= (x & 0x7F) << sh
            sh += 7
            if x < 0x80:
                return r, i
    try:
        while i < len(buf):
            key, i = varint(i)
            wt, here = key & 7, path + (key >> 3,)
            if wt == 0:
                _, i = varint(i)
            elif wt == 1:
                i += 8
            elif wt == 5:
                i += 4
            elif wt == 2:
                n, i = varint(i)
                chunk = buf[i:i + n]
                i += n
                if here == want:
                    try:
                        return chunk.decode("utf-8").strip()
                    except UnicodeDecodeError:
                        return ""
                if want[:len(here)] == here:
                    found = _proto_text(chunk, want, here)
                    if found:
                        return found
            else:
                return ""
    except IndexError:
        pass
    return ""


# ---------- Auswertung für SaySo ----------

def current(max_age_min=180):
    """Der Chat, in dem du wahrscheinlich gerade bist: der zuletzt fertig gewordene, der auf dich wartet."""
    cutoff = time.time() - max_age_min * 60
    for s in sessions(max_age_h=max_age_min / 60 + 1):
        if s["mtime"] < cutoff:
            break
        msgs, waiting = messages(s)
        if waiting and msgs:
            s.setdefault("title", "")
            return s
    return None


def containing(prompt, max_age_h=6):
    """Der Chat, in den ein SaySo-Prompt eingefügt und abgeschickt wurde (für die sichere Zuordnung)."""
    needle = _norm(prompt)[:80]
    if len(needle) < 30:
        return None
    for s in sessions(max_age_h):
        msgs, _ = messages(s)
        if any(r == "ich" and needle in _norm(t) for r, t in msgs[-30:]):
            return s
    return None


def recent_text(s, chars=6000, per_message=1600):
    """Die letzten Nachrichten wörtlich, neueste zuletzt, auf ein Budget gekürzt."""
    msgs, _ = messages(s)
    picked, used = [], 0
    for role, text in reversed(msgs):
        if len(text) > per_message:
            text = text[:per_message - 300] + " […] " + text[-250:]
        line = f"{'Ich' if role == 'ich' else 'KI'}: {text}"
        if used + len(line) > chars and picked:
            break
        picked.append(line)
        used += len(line)
    return "\n\n".join(reversed(picked))


def title(s):
    if s.get("title"):
        return s["title"]
    msgs, _ = messages(s)
    first = next((t for r, t in msgs if r == "ich"), "")
    if first:
        return " ".join(first.split()[:5])
    return Path(s.get("cwd") or "Chat").name

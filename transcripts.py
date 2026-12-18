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
TAIL_STEPS = (2_000_000, 8_000_000, 32_000_000, 96_000_000)   # von hinten lesen, bei Bedarf weiter zurück
TOOL_OUTPUT = (b'"tool_result"', b'"function_call_output"', b'"custom_tool_call_output"')
SYSTEM_TAGS = re.compile(r"<(system-reminder|command-[a-z]+|local-command-[a-z]+)>.*?</\1>", re.S)
CODEX_SKIP = ("<environment_context", "<user_instructions", "# AGENTS.md", "<permissions", "<turn_aborted")


def _norm(text):
    return re.sub(r"\s+", " ", text).strip().lower()


def _tail_lines(path, tail):
    """Zeilen vom Ende der Datei. Werkzeug-Ausgaben (oft riesig, ohne Chat-Text) werden nur als "tool" gemeldet,
    nicht geparst – so bleibt auch das Lesen von 30 MB schnell."""
    with open(path, "rb") as f:
        f.seek(0, 2)
        size = f.tell()
        f.seek(max(0, size - tail))
        data = f.read()
    lines = data.split(b"\n")
    if size > tail:
        lines = lines[1:]                       # erste Zeile ist angeschnitten
    for raw in lines:
        if any(t in raw[:4000] for t in TOOL_OUTPUT) or (len(raw) > 200_000 and b'"text"' not in raw[:4000]):
            yield "tool"
            continue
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

_read_cache = {}       # (Datei, Größe, Leselänge) -> Ergebnis: unveränderte Chats nicht neu lesen
_titles = {}           # Chat -> (Zeit, Titel)


def messages(s, min_mine=2):
    """-> (Liste [(rolle, text)], ob der Agent gerade fertig ist und auf dich wartet). rolle: 'ich' | 'ki'.
    Liest so weit zurück, bis mindestens `min_mine` deiner Nachrichten dabei sind (lange Agenten-Chats bestehen
    hinten oft nur aus Werkzeug-Ausgaben)."""
    try:
        if s["agent"] == "agy":
            return _agy(s)
        reader = _claude if s["agent"] == "claude" else _codex
        size = Path(s["path"]).stat().st_size
        for tail in TAIL_STEPS:
            key = (s["path"], size, tail)
            hit = _read_cache.get(key)
            if hit:
                msgs, waiting, extra = hit
                s.update(extra)
            else:
                msgs, waiting = reader(s, tail)
                _read_cache[key] = (msgs, waiting, {k: s[k] for k in ("title", "cwd") if s.get(k)})
                while len(_read_cache) > 64:
                    _read_cache.pop(next(iter(_read_cache)))
            if sum(r == "ich" for r, _ in msgs) >= min_mine or tail >= size:
                break
        return msgs, waiting
    except (OSError, sqlite3.Error):
        return [], False


def _claude(s, tail):
    out, last = [], ""
    for j in _tail_lines(s["path"], tail):
        if j == "tool":
            last = "tool"
            continue
        if j.get("isSidechain") or j.get("isMeta") or j.get("isCompactSummary"):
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


def _codex(s, tail):
    out, last = [], ""
    for j in _tail_lines(s["path"], tail):
        if j == "tool":
            last = "tool"
            continue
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

def current(max_age_min=180, fresh_min=30):
    """Der Chat, in dem du wahrscheinlich gerade bist.
    1. einer, der in der letzten halben Stunde fertig geworden ist und auf dich wartet (der neueste),
    2. sonst der zuletzt aktive, der gerade noch arbeitet (du schreibst schon die nächste Nachricht),
    3. sonst der neueste wartende der letzten Stunden."""
    now, waiting_old, busy = time.time(), None, None
    for s in sessions(max_age_h=max_age_min / 60 + 1):
        age = now - s["mtime"]
        if age > max_age_min * 60:
            break
        msgs, waiting = messages(s, min_mine=0)
        if not msgs:
            continue
        s.setdefault("title", "")
        if waiting and age <= fresh_min * 60:
            return s
        if not waiting and busy is None and age <= fresh_min * 60:
            busy = s
        if waiting and waiting_old is None:
            waiting_old = s
    return busy or waiting_old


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


def recent_text(s, chars=14000, per_message=1500, latest=5000):
    """Die letzten Nachrichten wörtlich, neueste zuletzt, auf ein Budget gekürzt.
    Die jeweils letzte Nachricht von dir und von der KI bekommt viel Platz – dort steht, worauf sich "das",
    "der Fehler" oder "mach weiter" bezieht."""
    msgs, _ = messages(s)
    picked, used, seen = [], 0, set()
    for role, text in reversed(msgs):
        limit = latest if role not in seen else per_message
        seen.add(role)
        if len(text) > limit:
            text = text[:limit - 400] + " […] " + text[-350:]
        line = f"{'Ich' if role == 'ich' else 'KI'}: {text}"
        if used + len(line) > chars and picked:
            break
        picked.append(line)
        used += len(line)
    return "\n\n".join(reversed(picked))


def title(s):
    if s.get("title"):
        return s["title"]
    hit = _titles.get(s["key"])
    if hit and time.time() - hit[0] < 600:
        return hit[1]
    msgs, _ = messages(s, min_mine=0)
    if s.get("title"):
        _titles[s["key"]] = (time.time(), s["title"])
        return s["title"]
    first = next((t for r, t in msgs if r == "ich"), "")
    if first:
        return " ".join(first.split()[:5])
    return Path(s.get("cwd") or "Chat").name

"""Installierte Skills (Claude Code, Codex, Antigravity) – nur lesen.

Die Spracherkennung verhunzt Skill-Namen ("an Ladies" statt "unlazy"). Darum sucht SaySo zu einem Diktat die
installierten Skills heraus, die am ehesten gemeint sind, und gibt sie dem Formulierer als Wortliste mit.
"""
import difflib
import re
import threading
import time
from pathlib import Path

HOME = Path.home()
TTL_S = 600
SKILL_WORD = re.compile(r"\bs[ck]h?ill?s?\b", re.I)          # Skill, Skills, Skil, Schkill …
USE_WORD = re.compile(r"(verwende[nt]?|benutze?n?|nutze?n?|nimm|nehm(?:en)?|mithilfe|use|using|starte?|lade?)", re.I)
STOP = set("""der die das den dem des ein eine einen einem und oder mit für von zu zum zur im in am an auf aus
bei nach über unter vor wie was wenn dann dass bitte mach mache nimm nutze verwende benutze skill skills
the a an of for to and with use""".split())

_lock = threading.Lock()


def _frontmatter(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            head = f.read(4000)
    except OSError:
        return "", ""
    m = re.match(r"---\s*\n(.*?)\n---", head, re.S)
    if not m:
        return "", ""
    block = m.group(1)
    name = re.search(r"^name:\s*['\"]?(.+?)['\"]?\s*$", block, re.M)
    desc = re.search(r"^description:\s*(.*(?:\n[ \t]+.*)*)", block, re.M)
    text = re.sub(r"\s+", " ", desc.group(1)).strip(" |>\"'") if desc else ""
    return (name.group(1).strip() if name else ""), text


_folders = {}          # Ordner -> (zeit, skills): jeder Ordner wird einzeln gemerkt


def _cached(key, load):
    with _lock:
        hit = _folders.get(key)
    if hit and time.time() - hit[0] < TTL_S:
        return hit[1]
    if hit:                                   # veraltet: alte Liste nutzen, im Hintergrund neu einlesen
        with _lock:
            _folders[key] = (time.time(), hit[1])
        threading.Thread(target=lambda: _store(key, load()), daemon=True).start()
        return hit[1]
    return _store(key, load())


def _store(key, value):
    with _lock:
        _folders[key] = (time.time(), value)
    return value


def _scan(folder, prefix=""):
    return _cached(str(folder), lambda: _scan_now(folder, prefix))


def _clean(name, desc):
    """Skill-Dateien sind fremder Text: Namen auf harmlose Zeichen, Beschreibungen ohne Tags/Zeilenumbrüche, gekürzt."""
    name = re.sub(r"[^A-Za-z0-9:_.-]", "-", name)[:64].strip("-")
    desc = re.sub(r"[<>`]", "", re.sub(r"\s+", " ", desc))[:140]
    return {"name": name, "desc": desc}


def _scan_now(folder, prefix=""):
    out = []
    folder = Path(folder)
    if not folder.is_dir():
        return out
    for md in folder.glob("*/SKILL.md"):
        name, desc = _frontmatter(md)
        name = name or md.parent.name
        if name.startswith("."):
            continue
        out.append(_clean(prefix + name, desc))
    return out


def _claude_plugins():
    return _cached("claude-plugins", _claude_plugins_now)


def _claude_plugins_now():
    out = []
    root = HOME / ".claude" / "plugins" / "cache"
    for md in root.glob("*/*/*/skills/*/SKILL.md"):        # cache/<marktplatz>/<plugin>/<version>/skills/<skill>
        plugin = md.parts[-5]
        name, desc = _frontmatter(md)
        out.append(_clean(f"{plugin}:{name or md.parent.name}", desc))
    return out


def installed(agent="", cwd=""):
    """Skills, die der Agent im Chat wirklich hat. agent '' = alle zusammen.
    Veraltete Ordner werden im Hintergrund erneuert, damit keine Anfrage auf das Einlesen warten muss."""
    found = []
    proj = Path(cwd) if cwd else None
    if agent in ("", "claude"):
        found += _scan(HOME / ".claude" / "skills") + _claude_plugins()
        if proj:
            found += _scan(proj / ".claude" / "skills")
    if agent in ("", "codex"):
        found += _scan(HOME / ".codex" / "skills") + _scan(HOME / ".agents" / "skills")
        if proj:
            found += _scan(proj / ".agents" / "skills") + _scan(proj / ".codex" / "skills")
    if agent in ("", "agy"):
        found += _scan(HOME / ".gemini" / "skills") + _scan(HOME / ".gemini" / "antigravity" / "skills")
        if proj:
            found += _scan(proj / ".agent" / "skills")
    seen, skills = set(), []
    for s in found:
        if s["name"] and s["name"].lower() not in seen:
            seen.add(s["name"].lower())
            base = s["name"].split(":")[-1]
            if "plain" not in s:
                s["plain"], s["sound"] = _squash(base), _sound(base)
                s["grams"] = (_grams(s["plain"]), _grams(s["sound"]))
                s["words"] = set(re.findall(r"[a-zäöüß]{5,}", (s["name"] + " " + s["desc"]).lower()))
            skills.append(s)
    return skills


def _grams(text):
    return frozenset(text[i:i + 2] for i in range(len(text) - 1))


def _squash(text):
    return re.sub(r"[^a-zäöüß0-9]", "", text.lower())


def _sound(text):
    """Grobe Lautform: so klingt es für eine deutsche Spracherkennung (lazy ≈ ladies ≈ läsi)."""
    s = _squash(text)
    for a, b in (("ä", "e"), ("ö", "o"), ("ü", "u"), ("ß", "s"), ("sch", "s"), ("ph", "f"), ("th", "t"),
                 ("ck", "k"), ("qu", "kv"), ("x", "ks"), ("c", "k"), ("z", "s"), ("w", "v"), ("y", "i"),
                 ("d", "t"), ("b", "p"), ("g", "k"), ("h", "")):
        s = s.replace(a, b)
    s = re.sub(r"[aeiou]+", "a", s)                       # Vokale klingen in Anglizismen beliebig
    return re.sub(r"(.)\1+", r"\1", s)


def candidates(text, agent="", cwd="", context="", limit=12):
    """Skills, die im Diktat gemeint sein könnten – leer, wenn das Diktat keinen Skill nennt."""
    words = re.findall(r"[\wäöüÄÖÜß-]+", text)
    low = [w.lower() for w in words]
    mentions = [i for i, w in enumerate(words) if SKILL_WORD.fullmatch(w)]
    uses = [i for i, w in enumerate(words) if USE_WORD.fullmatch(w)]       # "Verwende an Lazy" – ohne "Skill"
    skills = installed(agent, cwd)
    names = {_squash(s["name"].split(":")[-1]): s for s in skills}
    exact = [names[_squash(w)] for w in words if len(w) >= 5 and _squash(w) in names]
    if not mentions and not exact and not uses:
        return []

    scores = {s["name"]: 1.0 for s in exact}
    heard = {}                      # Wortgruppen rund um "Skill" bzw. hinter "verwende": dort steht der Name
    spans = [(max(0, i - 7), min(len(words), i + 6), 0.6) for i in mentions]
    spans += [(i + 1, min(len(words), i + 6), 0.72) for i in uses]          # ohne "Skill": strenger
    for lo, hi, floor in spans:
        for a in range(lo, hi):
            for n in (1, 2, 3):
                part = low[a:a + n]
                if a + n > hi or any(SKILL_WORD.fullmatch(w) for w in part):
                    continue
                if part[0] in STOP and (n == 1 or part[0] not in ("an", "en", "un", "in")):
                    continue                              # "an Lazy" = "unlazy": Vorsilben bleiben drin
                plain = _squash("".join(part))
                if len(plain) >= 3:
                    sound = _sound(plain)
                    old = heard.get(plain)
                    heard[plain] = (sound, _grams(plain), _grams(sound), min(floor, old[3]) if old else floor)
    m = difflib.SequenceMatcher(None, autojunk=False)
    for s in skills:
        best = scores.get(s["name"], 0.0)
        if s["plain"] in heard:
            best = 1.0
        for target, use_sound, w in ((s["plain"], False, 1.0), (s["sound"], True, 0.95)):
            lb = len(target)
            if not lb or best >= 1.0:
                continue
            gb = s["grams"][use_sound]
            ready = False
            for plain, (sound, gp, gs, floor) in heard.items():
                a, ga = (sound, gs) if use_sound else (plain, gp)
                la = len(a)
                need = max(floor, best) / w
                if 2 * min(la, lb) / (la + lb) < need:
                    continue
                if ga and gb and 2 * len(ga & gb) / (len(ga) + len(gb)) < need - 0.3:
                    continue                              # kaum gemeinsame Buchstabenpaare: kann nicht passen
                if not ready:
                    m.set_seq2(target)                    # teure Vorbereitung nur einmal je Skill
                    ready = True
                m.set_seq1(a)
                if m.quick_ratio() < need:
                    continue
                best = max(best, m.ratio() * w)
        if best >= 0.6:
            scores[s["name"]] = best
    best = sorted(scores, key=scores.get, reverse=True)[:limit]
    picked = [s for s in skills if s["name"] in best]
    picked.sort(key=lambda s: -scores[s["name"]])

    if mentions and len(picked) < limit:                  # "nimm passende Skills": nach Thema ergänzen
        topic = {w for w in re.findall(r"[a-zäöüß]{5,}", (text + " " + context).lower()) if w not in STOP}
        ranked = sorted(((len(topic & s["words"]), s) for s in skills if s["name"] not in best), key=lambda x: -x[0])
        picked += [s for n, s in ranked[:limit - len(picked)] if n >= 2]
    return picked


def block(text, agent="", cwd="", context=""):
    found = candidates(text, agent, cwd, context)
    if not found:
        return ""
    lines = "\n".join(f"- {s['name']}: {s['desc']}" if s["desc"] else f"- {s['name']}" for s in found)
    return f"<skills hinweis=\"installiert beim Empfänger, ähnlichste zuerst\">\n{lines}\n</skills>"

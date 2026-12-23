"""История заметок Heads up и You should know из Claude Code.

Их показывает встроенный плагин you-should-know@builtin. Закрытую карточку больше не открыть, а сам плагин хранит
только заголовки последних 50 в ~/.claude/plugins/store/cc-plugin-you-should-know_builtin-<хеш>.json (seen), без
времени, сессии и текста пояснения. Мы этот файл только читаем: сравниваем его seen с прошлым снимком и новые
заголовки дописываем в свою историю со временем, сессией и папкой проекта.

Прочитанной заметка считается, когда ее заголовок есть в known плагина: туда его дописывают Understood, Chat in main
session и "I knew this" на карточке. Такие записи истории получают read.

Снимает хук notify-hook на UserPromptSubmit и Stop (сессия та, чей хук сработал, если плагин не показал, что
заметку получила другая), а agentmeister headsup и окно настроек сначала досматривают то, что хуки пропустили.
"""
import fcntl
import glob
import json
import os
import sys
import time
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mnrhlib  # noqa: E402
from mnrhlib import CLAUDE_HOME, HOME, UUID_RE, tilde, tr  # noqa: E402

STORE_GLOB = os.path.join(CLAUDE_HOME, "plugins", "store", "cc-plugin-you-should-know_builtin-*.json")
# не в ~/.cache/agentmeister: историю не должна стереть уборка кеша
from mnrhlib import CACHE_HOME, CONFIG_HOME, STATE_HOME, app_dir  # noqa: E402
STATE = app_dir(STATE_HOME)
HISTORY = os.path.join(STATE, "headsup.jsonl")
# прошлый снимок файла плагина: размер и время, seen и offeredTurn сессий
MARK = os.path.join(STATE, "headsup-mark.json")
LOCK = os.path.join(STATE, "headsup.lock")
MAX_ENTRIES = 500
MAX_HEADLINE = 2000
# Learn more на карточке присылает в сессию сообщение с этой строкой и цитатой: тег и заголовок, потом пояснение.
# Хук снимает пояснение отсюда, плагин его нигде не хранит.
OFFER = "Here is a note offered by a side agent:"
MAX_DETAIL = 8000


def store_path():
    """Файл плагина; если их несколько (сменился хеш), самый свежий."""
    best, best_mtime = None, -1.0
    for path in glob.glob(STORE_GLOB):
        try:
            mtime = os.stat(path).st_mtime
        except OSError:
            continue
        if mtime > best_mtime:
            best, best_mtime = path, mtime
    return best


def _load_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _strings(items):
    return [x for x in items if isinstance(x, str) and x.strip()] if isinstance(items, list) else []


def offered(store):
    """{id сессии: offeredTurn} по sessions плагина: у сессии, которой заметку показали, offeredTurn новый."""
    out = {}
    for s in store.get("sessions") or []:
        if isinstance(s, dict) and isinstance(s.get("id"), str) and isinstance(s.get("offeredTurn"), str):
            out[s["id"]] = s["offeredTurn"]
    return out


def tags(store):
    return {s["id"]: s["tag"] for s in store.get("sessions") or []
            if isinstance(s, dict) and isinstance(s.get("id"), str) and isinstance(s.get("tag"), str)}


def mark_read(rows, known):
    """read у записей, чей заголовок плагин записал в known (без учета регистра, как сам плагин). Сколько отмечено."""
    known = {h[:MAX_HEADLINE].lower() for h in known}
    n = 0
    for r in rows:
        if not r.get("read") and r["headline"].lower() in known:
            r["read"] = True
            n += 1
    return n


def new_items(prev, cur):
    """Что дописано в seen после prev. Плагин дописывает в конец и срезает начало, повторно показанная заметка уходит
    в конец. Самое длинное начало cur, которое по порядку есть в prev, старое, все после него новое."""
    i = j = 0
    while i < len(cur):
        while j < len(prev) and prev[j] != cur[i]:
            j += 1
        if j == len(prev):
            break
        i += 1
        j += 1
    return cur[i:]


def read_history(path=None):
    out = []
    try:
        with open(path or HISTORY, encoding="utf-8") as f:
            for line in f:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict) and isinstance(row.get("headline"), str):
                    out.append(row)
    except OSError:
        pass
    return out


def write_history(rows):
    os.makedirs(STATE, exist_ok=True)
    rows = rows[-MAX_ENTRIES:]
    tmp = f"{HISTORY}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            for row in rows:
                f.write(json.dumps(row, ensure_ascii=False, separators=(",", ":")) + "\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, HISTORY)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def session_cwd(sid):
    """Папка сессии по ее переписке: поле cwd в первых строках."""
    if not UUID_RE.fullmatch(sid or ""):
        return None
    for path in glob.glob(os.path.join(glob.escape(CLAUDE_HOME), "projects", "*", sid + ".jsonl")):
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for _ in range(50):
                    line = f.readline()
                    if not line:
                        break
                    if '"cwd"' in line:
                        try:
                            cwd = json.loads(line).get("cwd")
                        except (ValueError, AttributeError):
                            continue
                        if isinstance(cwd, str) and cwd:
                            return cwd
        except OSError:
            continue
    return None


def capture(sid=None, cwd=None, now=None):
    """Сверить файл плагина с прошлым снимком и дописать новые заголовки. Возвращает, сколько дописано.
    Без изменений в файле плагина это stat и чтение маленького снимка."""
    path = store_path()
    if not path:
        return 0
    try:
        st = os.stat(path)
    except OSError:
        return 0
    mark = _load_json(MARK)
    stamp = [path, st.st_mtime_ns, st.st_size]
    if mark and mark.get("stamp") == stamp:
        return 0
    os.makedirs(STATE, exist_ok=True)
    with open(os.open(LOCK, os.O_WRONLY | os.O_CREAT, 0o600), "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return 0  # снимает другой хук; что он не увидит, заберет следующий
        mark = _load_json(MARK)  # пока ждали, снимок мог обновиться
        if mark and mark.get("stamp") == stamp:
            return 0
        store = _load_json(path)
        if store is None:
            return 0  # плагин как раз пишет файл
        cur = _strings(store.get("seen"))
        now_offered = offered(store)
        rows = read_history()
        added = 0
        if mark is None:
            # первый раз: заголовки, что уже лежат у плагина, без времени, их порядок известен
            have = {r["headline"] for r in rows}
            for h in cur:
                if h not in have:
                    rows.append({"ts": None, "headline": h[:MAX_HEADLINE], "session": None, "cwd": None,
                                 "tag": None, "source": "import"})
                    have.add(h)
                    added += 1
        else:
            fresh = new_items(_strings(mark.get("seen")), cur)
            if fresh:
                prev_offered = mark.get("offered") if isinstance(mark.get("offered"), dict) else {}
                changed = [k for k, v in now_offered.items() if prev_offered.get(k) != v]
                who, where = (sid, cwd) if sid else (None, None)
                if not (sid and sid in changed) and len(changed) == 1:
                    # плагин отметил другую сессию: заметка пришла туда, а хук сработал раньше у этой
                    who = changed[0]
                    where = cwd if who == sid else session_cwd(who)
                tag = tags(store).get(who) if who else None
                ts = time.time() if now is None else now
                for h in fresh:
                    h = h[:MAX_HEADLINE]
                    old = [r for r in rows if r["headline"] == h]
                    rows = [r for r in rows if r["headline"] != h]
                    row = {"ts": ts, "headline": h, "session": who, "cwd": where, "tag": tag,
                           "source": "hook" if sid else "scan"}
                    if old:
                        row["times"] = sum(int(r.get("times") or 1) for r in old) + 1
                        detail = next((r["detail"] for r in reversed(old) if r.get("detail")), None)
                        if detail:
                            row["detail"] = detail
                    rows.append(row)
                    added += 1
        if mark_read(rows, _strings(store.get("known"))) or added:
            write_history(rows)
        mnrhlib.write_json(MARK, {"stamp": stamp, "seen": cur, "offered": now_offered}, mode=0o600,
                           ensure_ascii=False, separators=(",", ":"))
        return added


def parse_offer(text):
    """(тег, заголовок, пояснение) из сообщения Learn more, иначе None. Сообщение выглядит так:
    Here is a note offered by a side agent:, пустая строка, "> Heads up · <заголовок>", ">", "> **...**", "> - ...".
    Текст, который человек дописал после цитаты, в пояснение не идет."""
    if not isinstance(text, str) or not text.startswith(OFFER):
        return None
    quoted = []
    for line in text[len(OFFER):].lstrip("\n").split("\n"):
        if line.startswith(">"):
            quoted.append(line[2:] if line.startswith("> ") else line[1:])
        elif quoted:
            break
    if not quoted or " · " not in quoted[0]:
        return None
    tag, headline = (x.strip() for x in quoted[0].split(" · ", 1))
    detail = "\n".join(quoted[1:]).strip("\n")
    if not tag or not headline or not detail:
        return None
    return tag, headline[:MAX_HEADLINE], detail[:MAX_DETAIL]


def _same(a, b):
    return " ".join(a.split()) == " ".join(b.split())


def attach(rows, offer, sid=None, cwd=None, ts=None):
    """Положить пояснение в заметку с тем же заголовком, своей сессии в первую очередь. Такой заметки нет
    (ее сняли до истории или история обрезана): новая запись. True, если rows изменились."""
    tag, headline, detail = offer
    same = [r for r in rows if _same(r["headline"], headline)]
    row = next((r for r in reversed(same) if sid and r.get("session") == sid), None) or (same[-1] if same else None)
    if row is None:
        rows.append({"ts": ts, "headline": headline, "session": sid, "cwd": cwd, "tag": tag, "source": "learn-more",
                     "detail": detail})
        return True
    changed = row.get("detail") != detail
    row["detail"] = detail
    if not row.get("tag"):
        row["tag"], changed = tag, True
    if sid and not row.get("session"):
        row["session"], row["cwd"], changed = sid, cwd or row.get("cwd"), True
    return changed


def _locked(fn):
    os.makedirs(STATE, exist_ok=True)
    with open(os.open(LOCK, os.O_WRONLY | os.O_CREAT, 0o600), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return fn()


def capture_detail(prompt, sid=None, cwd=None):
    """Сообщение Learn more из UserPromptSubmit: пояснение в историю. Возвращает True, если записали."""
    offer = parse_offer(prompt)
    if not offer:
        return False

    def save():
        rows = read_history()
        if attach(rows, offer, sid, cwd, time.time()):
            write_history(rows)
            return True
        return False
    return _locked(save)


def _transcript_offers():
    """Сообщения Learn more из всех переписок Claude Code: (offer, сессия, папка, время)."""
    marker = OFFER.encode()
    out = []
    for path in glob.glob(os.path.join(glob.escape(CLAUDE_HOME), "projects", "*", "*.jsonl")):
        try:
            with open(path, "rb") as f:
                data = f.read()
        except OSError:
            continue
        if marker not in data:
            continue
        for line in data.split(b"\n"):
            if marker not in line:
                continue
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if not isinstance(d, dict) or d.get("type") != "user" or not isinstance(d.get("message"), dict):
                continue
            content = d["message"].get("content")
            if isinstance(content, list):
                content = "".join(x.get("text", "") for x in content if isinstance(x, dict) and x.get("type") == "text")
            offer = parse_offer(content)
            if not offer:
                continue
            sid = d.get("sessionId") if isinstance(d.get("sessionId"), str) and UUID_RE.fullmatch(d["sessionId"]) else None
            cwd = d.get("cwd") if isinstance(d.get("cwd"), str) else None
            ts = None
            if isinstance(d.get("timestamp"), str):
                try:
                    ts = datetime.fromisoformat(d["timestamp"].replace("Z", "+00:00")).timestamp()
                except ValueError:
                    pass
            out.append((offer, sid, cwd, ts))
    return sorted(out, key=lambda x: x[3] or 0)


def backfill():
    """Один раз: пояснения Learn more из переписок, которые были до того, как хук начал их снимать."""
    done = os.path.join(STATE, "headsup-backfill.json")
    if os.path.exists(done):
        return 0
    found = _transcript_offers()

    def save():
        rows = read_history()
        n = sum(1 for offer, sid, cwd, ts in found if attach(rows, offer, sid, cwd, ts))
        if n:
            # записи из переписок старые: история идет по времени, без времени в начале
            rows.sort(key=lambda r: r.get("ts") or 0)
            write_history(rows)
        mnrhlib.write_json(done, {"at": time.time(), "found": len(found), "attached": n}, mode=0o600)
        return n
    return _locked(save)


def from_hook(payload):
    """Из notify-hook: никогда не падает, хук от этого не должен ломаться."""
    try:
        if not isinstance(payload, dict) or payload.get("hook_event_name") not in ("UserPromptSubmit", "Stop"):
            return 0
        sid = payload.get("session_id")
        sid = sid if isinstance(sid, str) and UUID_RE.fullmatch(sid) else None
        cwd = payload.get("cwd") if isinstance(payload.get("cwd"), str) else None
        added = capture(sid, cwd or None)
        if payload.get("hook_event_name") == "UserPromptSubmit":
            capture_detail(payload.get("prompt"), sid, cwd or None)
        return added
    except Exception:
        return 0


def scan():
    """Досмотреть то, что хуки пропустили: эти записи без сессии, если плагин не отметил ее сам. В первый раз
    еще и пояснения Learn more из старых переписок."""
    try:
        added = capture()
    except Exception:
        added = 0
    try:
        backfill()
    except Exception:
        pass
    return added


def forget(sid):
    """/forget удаляет сессию без следа: и ее заметки из истории."""
    if not UUID_RE.fullmatch(sid or ""):
        return
    rows = read_history()
    kept = [r for r in rows if r.get("session") != sid]
    if len(kept) != len(rows):
        write_history(kept)


def project_of(cwd):
    if not cwd:
        return None
    cwd = cwd.rstrip("/") or "/"
    return "~" if cwd == HOME else os.path.basename(cwd)


def entries(limit=None):
    """История новыми первыми, с project для показа."""
    rows = read_history()[::-1]
    if limit:
        rows = rows[:limit]
    for r in rows:
        r["project"] = project_of(r.get("cwd"))
    return rows


def when(ts):
    if not isinstance(ts, (int, float)):
        return tr("раньше", "earlier")
    t = time.localtime(ts)
    return time.strftime("%d.%m %H:%M" if t.tm_year == time.localtime().tm_year else "%d.%m.%Y", t)


def usage():
    print(tr("agentmeister headsup            заметки Heads up и You should know от Claude Code, новые первыми\n"
             "agentmeister headsup -n <N>     последние N (по умолчанию 20), --all все\n"
             "agentmeister headsup --json     то же в JSON\n"
             "\n"
             "Плагин Claude Code хранит только заголовки 50 последних заметок, без времени и пояснения.\n"
             "agentmeister записывает их сам, когда срабатывает хук notify-hook (agentmeister setup), и\n"
             f"хранит до {MAX_ENTRIES} в {tilde(HISTORY)}. Текст пояснения из карточки не сохраняется нигде.",
             "agentmeister headsup            Claude Code Heads up and You should know notes, newest first\n"
             "agentmeister headsup -n <N>     last N (20 by default), --all for all\n"
             "agentmeister headsup --json     the same as JSON\n"
             "\n"
             "The Claude Code plugin keeps only the headlines of the last 50 notes, with no time or explanation.\n"
             "agentmeister records them itself when the notify-hook fires (agentmeister setup) and\n"
             f"keeps up to {MAX_ENTRIES} in {tilde(HISTORY)}. The explanation text of the card is not saved anywhere."))


def main(argv):
    mnrhlib.soft_stdout()
    limit, as_json = 20, False
    args = list(argv)
    while args:
        a = args.pop(0)
        if a in ("-h", "--help", "help"):
            usage()
            return 0
        if a == "--json":
            as_json = True
        elif a == "--all":
            limit = None
        elif a == "-n" and args and args[0].isdigit():
            limit = int(args.pop(0)) or None
        else:
            print(tr(f"agentmeister headsup: не знаю {a}", f"agentmeister headsup: unknown argument {a}"), file=sys.stderr)
            return 2
    scan()
    rows = entries(limit)
    if as_json:
        json.dump(rows, sys.stdout, ensure_ascii=False)
        sys.stdout.write("\n")
        return 0
    if not rows:
        print(tr("Заметок пока нет." if store_path() else "Заметок нет: плагин you-should-know в Claude Code еще "
                 "ничего не показывал.",
                 "No notes yet." if store_path() else "No notes: the Claude Code you-should-know plugin has not "
                 "shown anything yet."))
        return 0
    for r in rows:
        place = r.get("project") or "-"
        print(f"{when(r.get('ts')):<11}  {place}")
        print(f"  {r['headline']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

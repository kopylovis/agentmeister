#!/usr/bin/env python3
"""agentmeister usage: токены и активное время по проектам и моделям из переписок Claude Code.

Берётся поле usage у ответов модели (одно на запрос, хотя строк в переписке у ответа бывает несколько) и время
строк. Активное время — сумма промежутков меньше 5 минут между соседними строками, вместе с субагентами.
Итоги по дням хранятся в ~/.local/state/agentmeister/usage/<id>.json и дочитываются только по новым строкам.
Это не кэш: Claude Code удаляет старые переписки, а итоги по ним остаются, пока их не сбросят
(agentmeister usage reset или кнопка в окне статистики). Удаление сессии в Agentmeister убирает и ее итоги.
"""
import glob
import json
import os
import re
import sys
import time
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import HOME, has_flag, tr, write_json  # noqa: E402
import claude_search  # noqa: E402

from mnrhlib import CACHE_HOME, CONFIG_HOME, STATE_HOME, app_dir  # noqa: E402
STORE = os.path.join(app_dir(STATE_HOME), "usage")
# до 1.6x итоги лежали в кэше, их переносит migrate()
LEGACY = os.path.join(app_dir(CACHE_HOME), "usage")
VERSION = 1
GAP = 300  # перерыв дольше 5 минут не считается работой
KINDS = ("input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
KIND_NAMES = ("вход", "выход", "кэш чт.", "кэш зап.")
KIND_NAMES_EN = ("input", "output", "cache rd", "cache wr")
RECENT_IDS = 64
TS = re.compile(rb'"timestamp":\s*"([^"]+)"')
CWD = re.compile(rb'"cwd":\s*"((?:[^"\\]|\\.)*)"')
TITLES = ((b'"custom-title"', "custom", "customTitle"), (b'"ai-title"', "ai", "aiTitle"),
          (b'"last-prompt"', "prompt", "lastPrompt"))


def cache_path(sid):
    return os.path.join(STORE, sid + ".json")


def migrate():
    """Итоги из старой папки в кэше переезжают в STORE. Что уже есть в STORE, не затирается."""
    if not os.path.isdir(LEGACY):
        return
    import shutil
    os.makedirs(STORE, mode=0o700, exist_ok=True)
    for name in os.listdir(LEGACY):
        src, dst = os.path.join(LEGACY, name), os.path.join(STORE, name)
        try:
            if os.path.isdir(src) and os.path.isdir(dst):
                for inner in os.listdir(src):
                    if not os.path.exists(os.path.join(dst, inner)):
                        shutil.move(os.path.join(src, inner), os.path.join(dst, inner))
            elif not os.path.exists(dst):
                shutil.move(src, dst)
        except OSError:
            pass
    shutil.rmtree(LEGACY, ignore_errors=True)


def reset():
    """Сбросить все итоги Claude Code и Codex. Только по явной просьбе: восстановить их уже нельзя."""
    import shutil
    migrate()
    shutil.rmtree(STORE, ignore_errors=True)


def drop(sid):
    try:
        os.remove(cache_path(sid))
    except OSError:
        pass


def epoch(ts):
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def files_of(path):
    """Переписка сессии и переписки её субагентов: {ключ: путь}."""
    sid = os.path.basename(path)[:-6]
    out = {"main": path}
    for p in glob.glob(os.path.join(glob.escape(os.path.join(os.path.dirname(path), sid)), "subagents", "*.jsonl")):
        out["subagents/" + os.path.basename(p)] = p
    return out


def fresh(path):
    return {"v": VERSION, "path": path, "cwd": None, "custom": None, "ai": None, "prompt": None,
            "files": {}, "days": {}, "spans": []}


def merge_spans(spans):
    out = []
    for a, b in sorted(spans):
        if out and a <= out[-1][1]:
            out[-1][1] = max(out[-1][1], b)
        else:
            out.append([a, b])
    return out


def answer(raw):
    """(id, модель, usage) ответа модели из строки переписки или None."""
    if b'"usage"' not in raw or b'"assistant"' not in raw:
        return None
    try:
        o = json.loads(raw.decode("utf-8", "replace"))
    except ValueError:
        return None
    msg = o.get("message") if isinstance(o, dict) and o.get("type") == "assistant" else None
    if not isinstance(msg, dict) or not isinstance(msg.get("usage"), dict):
        return None
    model = msg.get("model")
    if not isinstance(model, str) or not model or model.startswith("<"):
        return None
    return msg.get("id") or o.get("requestId") or o.get("uuid"), model, msg["usage"]


def answer_ids(path, first=False):
    """id ответов переписки по порядку, с first только самый первый."""
    out = []
    try:
        with open(path, "rb") as f:
            for raw in f:
                found = answer(raw)
                if found:
                    out.append(found[0])
                    if first:
                        break
    except OSError:
        pass
    return out


def find_copies(found, saved):
    """Ответвленная сессия и сжатая копия начинаются с ответов исходной, и эти ответы уже посчитаны в ней. Таким
    сессиям в "copied" пишется id последнего общего ответа, своим считается то, что после него. Решение хранится:
    исходную переписку Claude Code потом удалит. Родню видно по общему первому ответу. -> сессии, у которых
    что-то записали: их надо сохранить, даже если сама переписка не изменилась."""
    family, touched = {}, set()
    for sid, data in saved.items():
        if not data.get("first") and sid in found:
            data["first"] = (answer_ids(found[sid], first=True) or [None])[0]
            if data["first"]:
                touched.add(sid)
        if data.get("first"):
            family.setdefault(data["first"], []).append(sid)
    for sids in family.values():
        known = [s for s in sids if "copied" in saved[s] or s not in found]
        new = [s for s in sids if s not in known]
        if len(sids) < 2 or not new:
            continue
        new.sort(key=lambda s: (born(found[s]), s))
        older = set()
        for s in known + new:
            ids = answer_ids(found[s]) if s in found else []
            if s in new:
                shared = [i for i in ids if i in older]
                saved[s]["copied"] = shared[-1] if shared else None
                touched.add(s)
                if shared:
                    saved[s]["files"] = None  # общая часть уже могла попасть в итоги: посчитать заново
            older.update(ids)
    return touched


def born(path):
    try:
        st = os.stat(path)
    except OSError:
        return 0
    return getattr(st, "st_birthtime", st.st_mtime)


def read_file(data, key, path, st):
    f = data["files"].setdefault(key, {"ino": st.st_ino, "offset": 0, "last": None, "ids": []})
    with open(path, "rb") as fh:
        fh.seek(f["offset"])
        chunk = fh.read(st.st_size - f["offset"])
    end = chunk.rfind(b"\n") + 1
    days, spans, ids = data["days"], [], f["ids"]
    seen = set(ids)
    last = f["last"]
    # начало, скопированное из другой сессии, в ней и посчитано: ни токенов, ни времени
    copied = data.get("copied") if key == "main" and not f["offset"] else None
    for raw in chunk[:end].split(b"\n"):
        m = TS.search(raw)
        if not m:
            if key == "main":
                note_title(data, raw)
            continue
        t = epoch(m.group(1).decode("ascii", "replace"))
        if t is None:
            continue
        if copied is None:
            if last is not None and 0 <= t - last < GAP:
                spans.append([round(last), round(t)])
            if last is None or t > last:
                last = t
        if key == "main":
            if data["cwd"] is None:
                c = CWD.search(raw)
                if c:
                    try:
                        data["cwd"] = json.loads(b'"' + c.group(1) + b'"')
                    except ValueError:
                        pass
            note_title(data, raw)
        found = answer(raw)
        if not found:
            continue
        mid, model, u = found
        if copied is not None:
            if mid == copied:
                copied = None
                seen.add(mid)
                ids.append(mid)
            continue
        if mid in seen:  # у ответа из нескольких блоков usage повторяется в каждой строке
            continue
        seen.add(mid)
        ids.append(mid)
        row = days.setdefault(time.strftime("%Y-%m-%d", time.localtime(t)), {}).setdefault(model, [0] * 5)
        for i, k in enumerate(KINDS):
            v = u.get(k)
            if isinstance(v, int):
                row[i] += v
        row[4] += 1
    f["ids"] = ids[-RECENT_IDS:]
    f["last"] = last
    f["offset"] += end
    if spans:
        data["spans"] = merge_spans(data["spans"] + spans)
    return bool(end)


def note_title(data, raw):
    for marker, key, field in TITLES:
        if marker in raw:
            try:
                o = json.loads(raw.decode("utf-8", "replace"))
            except ValueError:
                return
            if isinstance(o, dict) and o.get(field):
                data[key] = o[field]
            return


def load(sid):
    try:
        with open(cache_path(sid), encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) and data.get("v") == VERSION and isinstance(data.get("days"), dict) else None


def update(sid, path, data, changed=False):
    files = files_of(path)
    stats = {}
    for key, p in files.items():
        try:
            stats[key] = os.stat(p)
        except OSError:
            pass
    if "main" not in stats:
        return None
    # переписанный файл (slim) или пропавший субагент: итоги по дням не вычесть, считаем заново
    kept = {k: data[k] for k in ("first", "copied") if k in data}
    if data.get("path") != path or data.get("files") is None or any(
            key not in stats or stats[key].st_ino != f.get("ino") or f.get("offset", 0) > stats[key].st_size
            for key, f in data["files"].items()):
        data = fresh(path)
        data.update(kept)
        # общего ответа в переписке больше нет: без него пропуск съел бы ее целиком
        if data.get("copied") and data["copied"] not in answer_ids(path):
            data["copied"] = None
    for key, st in stats.items():
        if data["files"].get(key, {}).get("offset") != st.st_size:
            changed = read_file(data, key, files[key], st) or changed
    if changed or not os.path.exists(cache_path(sid)):
        os.makedirs(STORE, mode=0o700, exist_ok=True)
        write_json(cache_path(sid), data, mode=0o600, ensure_ascii=False, separators=(",", ":"))
    return data


def refresh():
    """Итоги всех сессий: живые дочитываются, а сессии, чьи переписки Claude Code уже удалил, остаются как были."""
    migrate()
    found = claude_search.sessions()
    out = {}
    saved = {sid: load(sid) or {} for sid in found}
    gone = [os.path.basename(f)[:-5] for f in glob.glob(os.path.join(glob.escape(STORE), "*.json"))]
    saved.update((sid, data) for sid, data in ((s, load(s)) for s in gone if s not in found) if data)
    touched = find_copies(found, saved)
    for sid, path in found.items():
        try:
            data = update(sid, path, saved[sid], changed=sid in touched)
        except OSError:
            data = None
        if data:
            out[sid] = data
    out.update((sid, data) for sid, data in saved.items() if sid not in found)
    return out


def period_start(days):
    """Полночь первого дня периода: days=1 — сегодня, 7 — сегодня и 6 дней до него."""
    lt = time.localtime()
    return time.mktime((lt.tm_year, lt.tm_mon, lt.tm_mday - (days - 1), 0, 0, 0, 0, 0, -1))


def collect(days=7, project=None):
    """Сессии с расходом за период: [{sid, data, models: {модель: [4 вида, запросы]}, active, total}]."""
    since = period_start(days) if days else 0
    since_day = time.strftime("%Y-%m-%d", time.localtime(since)) if days else ""
    now = time.time()
    out = []
    import codex_usage
    from itertools import chain
    for sid, data in chain(refresh().items(), codex_usage.summaries()):
        if project and not claude_search.matches_project(data, project):
            continue
        models = {}
        for day, per in data["days"].items():
            if day < since_day:
                continue
            for model, row in per.items():
                acc = models.setdefault(model, [0] * 5)
                for i in range(5):
                    acc[i] += row[i]
        active = sum(max(0, min(b, now) - max(a, since)) for a, b in data["spans"] if b > since)
        if not models and active < 60:
            continue
        last = data["spans"][-1][1] if data["spans"] else None
        out.append({"sid": sid, "data": data, "models": models, "active": active, "last": last,
                    "total": sum(sum(r[:4]) for r in models.values())})
    return out


def num(n):
    if n >= 10 ** 9:
        return tr(f"{n / 1e9:.1f} млрд", f"{n / 1e9:.1f}B")
    if n >= 10 ** 7:
        return tr(f"{n / 1e6:.0f} млн", f"{n / 1e6:.0f}M")
    if n >= 10 ** 6:
        return tr(f"{n / 1e6:.1f} млн", f"{n / 1e6:.1f}M")
    if n >= 10 ** 4:
        return tr(f"{n / 1e3:.0f} тыс.", f"{n / 1e3:.0f}K")
    if n >= 1000:
        return tr(f"{n / 1e3:.1f} тыс.", f"{n / 1e3:.1f}K")
    return str(n)


def dur(sec):
    m = int(round(sec / 60))
    if m >= 60:
        return tr(f"{m // 60} ч {m % 60:02d} мин", f"{m // 60} h {m % 60:02d} min")
    return tr(f"{m} мин", f"{m} min")


def short(name, n=40):
    return name if len(name) <= n else "…" + name[-(n - 1):]


def table(title, head, rows):
    """Строки с выравниванием: первая колонка влево, остальные вправо."""
    rows = [head] + rows
    widths = [max(len(r[i]) for r in rows) for i in range(len(head))]
    lines = [title]
    for r in rows:
        lines.append("  " + r[0].ljust(widths[0]) + "".join("  " + c.rjust(w) for c, w in zip(r[1:], widths[1:])))
    return lines


def report(days=7, project=None, top=5):
    rows = collect(days, project)
    start = time.strftime('%d.%m', time.localtime(period_start(days))) if days else ""
    period = tr(f"за {days} дн. (с {start})", f"over {days} {'day' if days == 1 else 'days'} (since {start})") if days \
        else tr("за всё время", "for all time")
    where = tr(f" в проекте «{project}»", f" in project \"{project}\"") if project else ""
    if not rows:
        return tr(f"Claude Code / Codex {period}{where}: ни одной сессии с расходом.",
                  f"Claude Code / Codex {period}{where}: no sessions with usage."), False
    total = [0] * 5
    by_project, by_model, by_agent = {}, {}, {}
    for r in rows:
        name = short(claude_search.folder(r["data"]))
        p = by_project.setdefault(name, {"sessions": 0, "active": 0, "tok": [0] * 5})
        p["sessions"] += 1
        p["active"] += r["active"]
        agent = "Codex" if r["data"].get("agent") == "codex" else "Claude Code"
        counts = by_agent.setdefault(agent, [0] * 5)
        for model, row in r["models"].items():
            model = agent + " / " + model
            m = by_model.setdefault(model, {"sessions": 0, "tok": [0] * 5})
            m["sessions"] += 1
            for i in range(5):
                counts[i] += row[i]
                m["tok"][i] += row[i]
                p["tok"][i] += row[i]
                total[i] += row[i]
    active = sum(r["active"] for r in rows)
    kinds = tr(KIND_NAMES, KIND_NAMES_EN)
    lines = [tr(f"Claude Code / Codex {period}{where}: сессий {len(rows)}, активно {dur(active)}, запросов к модели {total[4]}.",
                f"Claude Code / Codex {period}{where}: {len(rows)} sessions, {dur(active)} active, {total[4]} model requests."),
             tr(f"Токены: всего {num(sum(total[:4]))}; ", f"Tokens: {num(sum(total[:4]))} total; ") + ", ".join(
                 f"{n} {num(v)}" for n, v in zip(tr(("вход", "выход", "чтение кэша", "запись в кэш"),
                                                    ("input", "output", "cache read", "cache write")), total)) + ".",
             ""]
    projects = sorted(by_project.items(), key=lambda kv: (-sum(kv[1]["tok"][:4]), kv[0]))
    lines += table(tr("По проектам:", "By project:"),
                   tr(["проект", "сессий", "время", "запросов"], ["project", "sessions", "time", "requests"]) + list(kinds),
                   [[name, str(p["sessions"]), dur(p["active"]), str(p["tok"][4]), *map(num, p["tok"][:4])]
                    for name, p in projects])
    lines.append("")
    lines += table(tr("По агентам:", "By agent:"),
                   tr(["агент", "токены", "запросов"], ["agent", "tokens", "requests"]) + list(kinds),
                   [[name, num(sum(row[:4])), str(row[4]), *map(num, row[:4])] for name, row in sorted(by_agent.items())])
    lines.append("")
    models = sorted(by_model.items(), key=lambda kv: (-sum(kv[1]["tok"][:4]), kv[0]))
    lines += table(tr("По моделям:", "By model:"),
                   tr(["модель", "сессий", "запросов"], ["model", "sessions", "requests"]) + list(kinds),
                   [[name, str(m["sessions"]), str(m["tok"][4]), *map(num, m["tok"][:4])] for name, m in models])
    heavy = sorted(rows, key=lambda r: -r["total"])[:max(0, top)]
    if heavy:
        lines += ["", tr("Самые тяжёлые сессии (по сумме токенов):", "Heaviest sessions (by total tokens):")]
        for r in heavy:
            out = sum(row[1] for row in r["models"].values())
            last = time.strftime("%d.%m %H:%M", time.localtime(r["last"])) if r["last"] else "?"
            lines.append(f"  {r['sid'][:8]}  {short(claude_search.folder(r['data']))}  {last}  {dur(r['active'])}  "
                         + tr(f"всего {num(r['total'])}, выход {num(out)}", f"total {num(r['total'])}, output {num(out)}")
                         + f"  «{claude_search.title(r['sid'], r['data'])}»")
    lines += ["", tr("Вход — токены без кэша; время — промежутки меньше 5 минут между событиями, вместе с субагентами.",
                     "Input is tokens without cache; time is gaps under 5 minutes between events, subagents included.")]
    return "\n".join(lines), False


TOOL = {
    "name": "usage_report",
    "description": (
        "Расход Claude Code и Codex на этом Mac за период: по проектам и моделям число сессий, активное время, запросы "
        "к модели и токены (вход, выход, чтение и запись кэша), плюс самые тяжёлые сессии с названиями. Только "
        "читает переписки. Используй, когда спрашивают, сколько ушло токенов или времени, какой проект или "
        "модель съедает больше, что за сессия так раздулась."),
    "annotations": {"readOnlyHint": True},
    "inputSchema": {
        "type": "object",
        "properties": {
            "days": {"type": "integer", "description": "за сколько последних дней, считая сегодня; по умолчанию 7, 0 — за всё время"},
            "project": {"type": "string", "description": "только этот проект: имя папки или его начало, «~» — домашний каталог"},
            "top": {"type": "integer", "description": "сколько самых тяжёлых сессий показать, по умолчанию 5"},
        },
    },
}


def handle(a):
    days = a.get("days")
    days = 7 if days is None else int(days)
    if days < 0:
        return tr("days — число дней, 0 или больше.", "days is a number of days, 0 or more."), True
    return report(days=days, project=a.get("project") or None, top=int(a.get("top") or 5))


USAGE = """agentmeister usage [--days N] [--project P] [--top N]
  токены и активное время Claude Code и Codex по проектам и моделям
  --days N     за N последних дней, считая сегодня (по умолчанию 7; 0 — за всё время)
  --project P  только этот проект: имя папки или его начало, ~ — домашний каталог
  --top N      сколько самых тяжёлых сессий показать (по умолчанию 5)
agentmeister usage reset -y
  стереть всю накопленную статистику (итоги переживают удаление переписок и очистку кэша)"""
USAGE_EN = """agentmeister usage [--days N] [--project P] [--top N]
  Claude Code and Codex tokens and active time by project and model
  --days N     the last N days, today included (7 by default; 0 for all time)
  --project P  only this project: a folder name or its start, ~ for the home folder
  --top N      how many of the heaviest sessions to show (5 by default)
agentmeister usage reset -y
  erase all accumulated usage (totals outlive deleted transcripts and cache clearing)"""


def main(argv):
    if has_flag(argv, "-h", "--help"):
        print(tr(USAGE, USAGE_EN))
        return 0
    if argv[:1] == ["reset"]:
        if argv[1:] != ["-y"]:
            print(tr("agentmeister usage reset -y: стереть всю статистику Claude Code и Codex. Вернуть ее нельзя.",
                     "agentmeister usage reset -y: erase all Claude Code and Codex usage. It can't be brought back."),
                  file=sys.stderr)
            return 2
        reset()
        print(tr("Статистика сброшена", "Usage reset"))
        return 0
    opts = {"--days": "7", "--project": None, "--top": "5"}
    short = {"-d": "--days", "-p": "--project", "-t": "--top"}
    i = 0
    while i < len(argv):
        a = short.get(argv[i], argv[i])
        if "=" in a and a.split("=", 1)[0] in opts:
            a, v = a.split("=", 1)
            opts[a] = v
            i += 1
            continue
        if a not in opts or i + 1 >= len(argv):
            print(tr(f"agentmeister usage: не понимаю {argv[i]}\n\n{USAGE}",
                     f"agentmeister usage: unknown argument {argv[i]}\n\n{USAGE_EN}"), file=sys.stderr)
            return 2
        opts[a] = argv[i + 1]
        i += 2
    for k in ("--days", "--top"):
        if not opts[k].isdigit():
            print(tr(f"agentmeister usage: после {k} нужно число", f"agentmeister usage: {k} needs a number"), file=sys.stderr)
            return 2
    text, err = report(days=int(opts["--days"]), project=opts["--project"], top=int(opts["--top"]))
    print(text)
    return 1 if err else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

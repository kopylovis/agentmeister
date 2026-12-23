"""agentmeister skills: какие скиллы видят Claude Code и Codex, где копии разошлись, что сломано и сколько это весит.

Claude Code читает ~/.claude/skills, Codex ~/.agents/skills и ~/.codex/skills. Один и тот же скилл часто лежит копиями, и
правка в одной до другой не доходит. Здесь копии сравниваются, а link заменяет одну из них ссылкой на другую. Прежняя
папка не удаляется, а уходит в STATE/skills-backup.

Проверка только читает: команды, названные в скиллах, не запускаются, смотрим лишь, есть ли такой файл."""
import hashlib
import json
import os
import re
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import BAD, CLAUDE_HOME, HOME, OK, STATE_HOME, WARN, app_dir, paint, tilde, tr  # noqa: E402

AGENTS = ("claude", "codex")
NAMES = {"claude": "Claude Code", "codex": "Codex"}
# synced ведет приложение Claude, .system сам Codex, остальное со точкой тоже служебное
SKIP = {"synced"}
MAX_FILE = 4 << 20


def codex_home():
    return os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex")


def folders(agent):
    """Папки скиллов агента, первая та, куда кладем новые."""
    if agent == "claude":
        return [os.path.join(CLAUDE_HOME, "skills")]
    return [os.path.join(HOME, ".agents", "skills"), os.path.join(codex_home(), "skills")]


def rules_file(agent):
    return os.path.join(CLAUDE_HOME, "CLAUDE.md") if agent == "claude" else os.path.join(codex_home(), "AGENTS.md")


def installed(agent):
    """{имя: путь} скиллов агента. Сюда же попадают ссылки, которые никуда не ведут."""
    out = {}
    for folder in folders(agent):
        try:
            names = sorted(os.listdir(folder))
        except OSError:
            continue
        for name in names:
            path = os.path.join(folder, name)
            if name.startswith(".") or name in SKIP or name in out:
                continue
            if os.path.islink(path) and not os.path.exists(path) or os.path.isfile(os.path.join(path, "SKILL.md")):
                out[name] = path
    return out


def files(root):
    """{путь внутри скилла: файл}. Мусор системы и следы запуска скриптов в сравнении не участвуют."""
    out = {}
    for folder, dirs, names in os.walk(root):
        dirs[:] = sorted(d for d in dirs if d not in ("__pycache__", ".git", "node_modules"))
        for name in names:
            if name != ".DS_Store" and not name.endswith(".pyc"):
                path = os.path.join(folder, name)
                out[os.path.relpath(path, root)] = path
    return out


def digest(path):
    try:
        with open(path, "rb") as f:
            return hashlib.sha256(f.read(MAX_FILE)).hexdigest(), os.path.getsize(path)
    except OSError:
        return None


def differing(a, b):
    """Файлы, которые у двух копий скилла разные или есть только в одной."""
    left, right = files(a), files(b)
    return sorted(name for name in left.keys() | right.keys()
                  if name not in left or name not in right or digest(left[name]) != digest(right[name]))


def newest(path):
    """Когда скилл меняли в последний раз."""
    times = []
    for p in files(path).values():
        try:
            times.append(os.path.getmtime(p))
        except OSError:
            pass
    return max(times, default=0)


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(MAX_FILE)
    except OSError:
        return ""


def header(text):
    """({поле: значение} верхнего уровня из заголовка SKILL.md, что в нем не так или None). Полный YAML не нужен: сюда
    попадает только то, на чем разбор у Codex останавливается, а Claude Code прощает."""
    m = re.match(r"---\r?\n(.*?)\r?\n---\s*(?:\r?\n|$)", text, re.S)
    if not m:
        return {}, tr("в SKILL.md нет заголовка", "SKILL.md has no front matter")
    fields, problem, key = {}, None, None
    for line in m.group(1).splitlines():
        field = re.match(r"([A-Za-z_][\w-]*):(?:\s+(.*))?$", line)
        if not field:
            if key and line[:1] in (" ", "\t"):  # продолжение длинного значения
                fields[key] = (fields[key] + " " + line.strip()).strip()
            continue
        key, value = field.group(1), (field.group(2) or "").strip()
        if value[:1] not in ("'", '"', "|", ">", "[", "{") and re.search(r":\s", value):
            problem = problem or tr(f"в поле {key} двоеточие с пробелом: значение нужно взять в кавычки, иначе Codex не прочтет скилл",
                                    f"{key} has a colon followed by a space: quote the value, or Codex can't read the skill")
        fields[key] = "" if value in ("|", ">", "|-", ">-") else value
    for need in ("name", "description"):
        if not fields.get(need):
            problem = problem or tr(f"в заголовке нет {need}", f"the front matter has no {need}")
    return fields, problem


def subcommands(tool):
    """Подкоманды программы с раскладкой bin/<имя> и libexec/<имя>/: имена файлов и ветки case. None, если раскладка
    другая. Программа не запускается."""
    exe = shutil.which(tool)
    if not exe:
        return None
    exe = os.path.realpath(exe)
    if not read(exe).startswith("#!"):  # /usr/bin/swift тоже лежит рядом с /usr/libexec/swift, но подкоманды там не файлы
        return None
    lib = os.path.join(os.path.dirname(os.path.dirname(exe)), "libexec", tool)
    if not os.path.isdir(lib):
        return None
    out = {os.path.splitext(n)[0] for n in os.listdir(lib)}
    for script in [exe] + [os.path.join(lib, n) for n in os.listdir(lib) if n.endswith(".sh")]:
        for branch in re.findall(r"^\s*([\w|-]+)\)", read(script), re.M):
            out.update(branch.split("|"))
    return out


def missing(path):
    """Чего из названного в скилле на диске нет: свои скрипты и подкоманды своих программ."""
    out = []
    for name, file in sorted(files(path).items()):
        if not name.endswith(".md"):
            continue
        code = "\n".join(re.findall(r"```.*?```|`[^`\n]+`", read(file), re.S))
        # скрипт самого скилла по полному пути: ~/.claude/skills/<имя>/x.sh
        for ref in re.findall(r"~/\.(?:claude|agents|codex)/skills/[\w./-]+\.(?:sh|py|js|mjs|rb)\b", code):
            if not os.path.exists(os.path.expanduser(ref)):
                out.append(ref)
        # программа и подкоманда: у agentmeister вторым словом бывает проект, поэтому ее не проверяем
        for tool, sub in re.findall(r"(?:^|[`\s;&|(])([a-z][\w-]+) ([a-z][\w-]+)\b", code):
            if tool == "agentmeister":
                continue
            known = SUBCOMMANDS.setdefault(tool, subcommands(tool))
            if known is not None and sub not in known:
                out.append(f"{tool} {sub}")
    return list(dict.fromkeys(out))


SUBCOMMANDS = {}


def report():
    """Все скиллы и вес того, что агент читает в начале каждой сессии. Словарь для --json и приложения."""
    have = {agent: installed(agent) for agent in AGENTS}
    skills = []
    for name in sorted({n for a in AGENTS for n in have[a]}, key=str.lower):
        item, notes, live = {"name": name, "agents": {}}, [], {}
        for agent in AGENTS:
            path = have[agent].get(name)
            if not path:
                continue
            real = os.path.realpath(path)
            ok = os.path.isfile(os.path.join(path, "SKILL.md"))
            item["agents"][agent] = {"path": path, "real": real, "link": os.path.islink(path), "broken": not ok}
            if ok:
                live[agent] = path
        state = "ok"
        if len(live) < len(item["agents"]):
            state = "broken"
            notes.append(tr("ссылка никуда не ведет", "the link leads nowhere"))
        elif len(live) == 1:
            state = "single"
        elif os.path.realpath(live["claude"]) != os.path.realpath(live["codex"]):
            item["differs"] = differing(live["claude"], live["codex"])
            state = "differs" if item["differs"] else "copies"
            if item["differs"]:
                item["newer"] = max(AGENTS, key=lambda a: newest(live[a]))
        problems = []
        # заголовок строго читает только Codex: без него на этом Mac или у скилла одного Claude Code это не ошибка
        strict = os.path.realpath(live["codex"]) if "codex" in live and shutil.which("codex") else None
        for path in dict.fromkeys(os.path.realpath(p) for p in live.values()):
            fields, problem = header(read(os.path.join(path, "SKILL.md")))
            item.setdefault("description", fields.get("description", "").strip("'\""))
            problems += [problem] if problem and path == strict else []
            problems += [tr(f"нет {ref}", f"{ref} doesn't exist") for ref in missing(path)]
        item.update(state=state, problems=list(dict.fromkeys(notes + problems)),
                    weight=sum(len(s.encode()) for s in (name, item.get("description", ""))))
        skills.append(item)
    rules = {}
    for agent in AGENTS:
        path = rules_file(agent)
        if os.path.isfile(path):
            rules[agent] = {"path": path, "real": os.path.realpath(path), "bytes": os.path.getsize(path)}
    load = {agent: sum(s["weight"] for s in skills if agent in s["agents"] and not s["agents"][agent]["broken"]) for agent in AGENTS}
    return {"skills": skills, "rules": rules, "load": load,
            "shared": len({r["real"] for r in rules.values()}) == 1 and len(rules) == 2}


def attention(skills):
    """Скиллы, с которыми что-то не так: разошлись, ссылка сломана или названо то, чего нет."""
    return [s for s in skills if s["state"] in ("differs", "broken") or s["problems"]]


def backup(path):
    """Убрать папку или ссылку из скиллов в резервную папку. Возвращает новое место."""
    base = os.path.join(app_dir(STATE_HOME), "skills-backup", time.strftime("%Y-%m-%d-%H%M%S"))
    to = os.path.join(base, os.path.relpath(path, HOME) if path.startswith(HOME + "/") else path.lstrip("/"))
    os.makedirs(os.path.dirname(to), exist_ok=True)
    if os.path.lexists(to):
        raise ValueError(tr(f"{tilde(to)} уже есть", f"{tilde(to)} already exists"))
    os.rename(path, to)  # не shutil.move: при отказе он копирует и удаляет по частям
    return to


def link(name, source):
    """У другого агента этот скилл становится ссылкой на версию source. Возвращает (ссылка, куда ведет, резервная копия)."""
    if source not in AGENTS:
        raise ValueError(tr("--from claude или codex", "--from claude or codex"))
    other = AGENTS[1 - AGENTS.index(source)]
    path = installed(source).get(name)
    if not path or not os.path.isfile(os.path.join(path, "SKILL.md")):
        raise ValueError(tr(f"у {NAMES[source]} нет скилла {name}", f"{NAMES[source]} has no skill {name}"))
    target, at = os.path.realpath(path), installed(other).get(name) or os.path.join(folders(other)[0], name)
    if os.path.lexists(at) and os.path.realpath(at) == target:
        return at, target, None
    os.makedirs(os.path.dirname(at), exist_ok=True)
    kept = backup(at) if os.path.lexists(at) else None
    try:
        os.symlink(target, at)
    except OSError:
        if kept:
            os.rename(kept, at)
        raise
    return at, target, kept


def unlink(name):
    """Убрать ссылки этого скилла, которые никуда не ведут."""
    out = []
    for agent in AGENTS:
        path = installed(agent).get(name)
        if path and os.path.islink(path) and not os.path.exists(path):
            out.append((path, backup(path)))
    if not out:
        raise ValueError(tr(f"у {name} нет сломанных ссылок", f"{name} has no broken links"))
    return out


def size(n):
    return tr(f"{n / 1024:.1f} КБ".replace(".", ","), f"{n / 1024:.1f} KB")


def state_text(s):
    one = next(iter(s["agents"]))
    return {"ok": tr("одна папка у обоих", "one folder for both"),
            "copies": tr("одинаковые копии", "identical copies"),
            "single": tr(f"только у {NAMES[one]}", f"{NAMES[one]} only"),
            "broken": tr("сломана ссылка", "broken link"),
            "differs": tr("разошлись", "differ") + (f", {tr('новее у', 'newer in')} {NAMES[s['newer']]}: {', '.join(s['differs'][:3])}"
                                                    + (f" {tr('и еще', 'and')} {len(s['differs']) - 3}" if len(s["differs"]) > 3 else "")
                                                    if s.get("differs") else "")}[s["state"]]


def show(data):
    for s in data["skills"]:
        mark = BAD if s["state"] == "broken" else WARN if s["state"] == "differs" or s["problems"] else OK if len(s["agents"]) == 2 else "-"
        print(f"{mark} {s['name']:<34} {paint(state_text(s), '2')}")
        for p in s["problems"]:
            print(f"    {p}")
    if not data["skills"]:
        print(tr("Скиллов нет.", "No skills."))
    print()
    for agent in AGENTS:
        rule = data["rules"].get(agent)
        print(tr(f"{NAMES[agent]} читает в каждой сессии: правила {size(rule['bytes']) if rule else 'нет'}, описания скиллов {size(data['load'][agent])}",
                 f"{NAMES[agent]} reads in every session: rules {size(rule['bytes']) if rule else 'none'}, skill descriptions {size(data['load'][agent])}"))
    if any(s["state"] in ("differs", "copies") for s in data["skills"]):
        print(tr("Свести копии: agentmeister skills link <имя> --from claude или codex. Прежняя папка уйдет в резервную копию.",
                 "Merge copies: agentmeister skills link <name> --from claude or codex. The old folder goes to a backup."))
    if any(s["state"] == "broken" for s in data["skills"]):
        print(tr("Убрать сломанную ссылку: agentmeister skills unlink <имя>.", "Remove a broken link: agentmeister skills unlink <name>."))


USAGE = """agentmeister skills [check] [--json]          скиллы Claude Code и Codex: где копии разошлись, какие ссылки сломаны, каких скриптов
                                              и команд нет и сколько текста агент читает в каждой сессии. Код выхода 1, если есть что чинить
agentmeister skills link <имя> --from claude|codex   сделать скилл другого агента ссылкой на эту версию
agentmeister skills unlink <имя>              убрать ссылки, которые никуда не ведут

Прежние папки не удаляются, а уходят в ~/.local/state/agentmeister/skills-backup."""
USAGE_EN = """agentmeister skills [check] [--json]          skills of Claude Code and Codex: which copies differ, which links are broken, which scripts
                                              and commands don't exist, and how much text the agent reads in every session. Exit code 1 if something needs fixing
agentmeister skills link <name> --from claude|codex  turn the other agent's skill into a link to this version
agentmeister skills unlink <name>             remove links that lead nowhere

Old folders aren't deleted, they go to ~/.local/state/agentmeister/skills-backup."""


def main(args):
    if any(a in ("-h", "--help", "help") for a in args):
        print(tr(USAGE, USAGE_EN))
        return 0
    try:
        if args[:1] == ["link"] and len(args) == 4 and args[2] == "--from":
            at, target, kept = link(args[1], args[3])
            print(f"{OK} {tilde(at)} → {tilde(target)}" + (tr(f", прежнее в {tilde(kept)}", f", the old one is in {tilde(kept)}") if kept else ""))
            problem = header(read(os.path.join(target, "SKILL.md")))[1] if args[3] == "claude" else None
            if problem:
                print(f"{WARN} {problem}")
            return 0
        if args[:1] == ["unlink"] and len(args) == 2:
            for path, kept in unlink(args[1]):
                print(f"{OK} " + tr(f"{tilde(path)} убрана в {tilde(kept)}", f"{tilde(path)} moved to {tilde(kept)}"))
            return 0
    except ValueError as e:
        print(f"{BAD} {e}", file=sys.stderr)
        return 2
    except PermissionError as e:
        print(f"{BAD} " + tr(f"нет доступа к {tilde(e.filename or '')}. Из сессии через proxy скиллы только читаются: выполни команду в обычном "
                             "терминале или в Настройках Agentmeister",
                             f"no access to {tilde(e.filename or '')}. A proxied session can only read skills: run the command in a regular "
                             "terminal or use Agentmeister Settings"), file=sys.stderr)
        return 1
    if [a for a in args if a != "--json"] not in ([], ["check"]):
        print(tr(USAGE, USAGE_EN), file=sys.stderr)
        return 2
    data = report()
    if "--json" in args:
        print(json.dumps(data, ensure_ascii=False))
        return 0
    show(data)
    return 1 if attention(data["skills"]) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

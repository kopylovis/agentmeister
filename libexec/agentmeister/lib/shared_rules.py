"""Общие правила, скиллы и субагенты: сессия через proxy их читает, но не меняет.

Их читают все следующие сессии, в том числе вне песочницы, поэтому строка, дописанная изнутри, сработала бы там.
Закрыты сами файлы и папки, а если это ссылки, то и место, куда они ведут на запуске: иначе запрет обходился бы
правкой репозитория с правилами. Репозиторий, где лежит CLAUDE.md или AGENTS.md, закрыт целиком, вместе с .git:
хук или настройка git в нем выполнились бы у пользователя на git pull.

Не закрыто то, куда Claude Code пишет сам: ~/.claude/settings.json (/config, /model, тема, авто-память), плагины,
workflows и skills/synced со skills/.trash, куда он качает скиллы из claude.ai. У Codex открыта skills/.system: свои
скиллы он обновляет там при запуске."""
import os
import re

from mnrhlib import CACHE_HOME, CLAUDE_HOME, CONFIG_HOME, HOME, STATE_HOME, tilde, tr

CLAUDE_DIRS = ("skills", "agents", "commands", "rules", "output-styles")
CODEX_DIRS = ("skills", "agents", "prompts")
SKILLS_OPEN = ("synced", ".trash")


def codex_home():
    return os.environ.get("CODEX_HOME") or os.path.join(HOME, ".codex")


def claude_homes():
    return list(dict.fromkeys([CLAUDE_HOME, os.environ.get("CLAUDE_CONFIG_DIR") or CLAUDE_HOME]))


def places():
    """(файлы правил, папки скиллов и команд)"""
    claude = claude_homes()
    files = [os.path.join(c, "CLAUDE.md") for c in claude] + \
        [os.path.join(codex_home(), name) for name in ("AGENTS.md", "AGENTS.override.md")]
    return files, [os.path.join(c, name) for c in claude for name in CLAUDE_DIRS] + [os.path.join(HOME, ".agents", "skills")] + \
        [os.path.join(codex_home(), name) for name in CODEX_DIRS]


def before_codex(cmd):
    """Завести skills до песочницы Codex: изнутри он эту папку уже не создаст и остался бы без своих .system."""
    if "codex" in [os.path.basename(a) for a in cmd[:3]]:  # третьим после caffeinate -is
        try:
            os.makedirs(os.path.join(codex_home(), "skills"), exist_ok=True)
        except OSError:
            pass


def own_path(path):
    """Путь самой ссылки: папки над ней раскрыты, она нет. Таким его видит песочница, когда ссылку удаляют."""
    path = os.path.abspath(path)
    return os.path.join(os.path.realpath(os.path.dirname(path)), os.path.basename(path))


def inside(path, base):
    return path == base or path.startswith(base.rstrip("/") + "/")


def repo_of(path):
    """Корень репозитория git над path или None."""
    while path != "/":
        if os.path.exists(os.path.join(path, ".git")):
            return path
        path = os.path.dirname(path)
    return None


def links_in(folder):
    """Ссылки в папке скиллов: на саму папку, на скиллы и на SKILL.md внутри них."""
    out = [folder] if os.path.islink(folder) else []
    try:
        names = sorted(os.listdir(folder))
    except OSError:
        return out
    for name in names:
        entry = os.path.join(folder, name)
        out += [p for p in (entry, os.path.join(entry, "SKILL.md")) if os.path.islink(p)]
    return out


def here():
    try:
        return os.path.realpath(os.getcwd())
    except OSError:
        return HOME  # папку, из которой запускали, удалили


def closed(cwd):
    """(что закрыть, что внутри закрытого оставить открытым). cwd: папка сессии."""
    files, folders = places()
    out = []

    def add(path):
        if not any(inside(path, p) for p in out):
            out.append(path)

    # закрыть папку, внутри которой живут агенты и их состояние, значит сломать сессию: ссылка на такую не в счет
    needed = [os.path.realpath(p) for p in (HOME, CLAUDE_HOME, codex_home(), CONFIG_HOME, CACHE_HOME, STATE_HOME)]

    def fits(path):
        return bool(path) and not any(inside(p, path) for p in needed)

    for path in files + folders:
        add(own_path(path))
    for path in files:
        if os.path.islink(path):
            target = os.path.realpath(path)
            for place in (repo_of(target), target):
                if fits(place):
                    add(place)
                    break
    for folder in folders:
        for link in links_in(folder):
            target = os.path.realpath(link)
            repo = repo_of(target)
            # скилл из проекта самой сессии: над ним в ней и работают
            if fits(target) and not inside(cwd, repo or target):
                add(target)
    # каждому только свое: synced в папке Codex или .system в папке Claude Code другой агент прочитал бы как скилл
    own = [(os.path.join(c, "skills"), SKILLS_OPEN) for c in claude_homes()] + [(os.path.join(codex_home(), "skills"), (".system",))]
    keep = [os.path.join(os.path.realpath(folder), name) for folder, names in own for name in names]
    return out, [p for p in dict.fromkeys(keep) if any(inside(p, c) for c in out)]


def sbpl_regex(text):
    """Строка как литерал регулярного выражения профиля песочницы."""
    return "".join("\\" + c if c in ".^$*+?()[]{}|\\/\"" else c for c in text)


# Не только большие буквы: диск Mac считает теми же s, k и st еще и эти символы (проверено на APFS)
SAME_LETTERS = {"s": "(s|S|\u017f)", "k": "(k|K|\u212a)", "st": "((s|S|\u017f)(t|T)|\ufb05|\ufb06)"}


def any_case(text):
    """Регулярное выражение профиля для имени в любом регистре."""
    return "".join(SAME_LETTERS.get(c) or (f"({c}|{c.upper()})" if c.isalpha() else sbpl_regex(c))
                   for c in re.findall("st|.", text.lower()))


def any_case_lines(paths):
    """Запрет на закрытые пути, которых еще нет, в любом регистре. Имя существующего файла ядро берет с диска, а новому
    верит как набрано: ~/.claude/Rules профиль с rules мог бы пропустить, а прочитали бы его потом как rules."""
    rules = []
    for path in paths:
        if os.path.lexists(path):
            continue
        base = os.path.dirname(path)
        while not os.path.isdir(base):
            base = os.path.dirname(base)
        rest = path[len(base.rstrip("/")):]
        rules.append(f'(regex #"^{sbpl_regex(base.rstrip("/"))}{any_case(rest)}(/|$)")')
    return [f"(deny file-write* file-link {' '.join(rules)})"] if rules else []


def sandbox():
    """(строки профиля, параметры) для сессии в текущей папке. Папки над закрытым нельзя переименовать или подменить."""
    import host_run
    shut, keep = closed(here())
    found = {"SHUT": shut, "OPEN": keep, "UP": host_run.parents(*shut)}

    def refs(kind, kind_filter):
        return " ".join(f'({kind_filter} (param "RULES_{kind}{i}"))' for i in range(len(found[kind])))

    lines = [f"(deny file-write* file-link {refs('SHUT', 'subpath')})", *any_case_lines(shut)]
    if keep:
        lines.append(f"(allow file-write* file-link {refs('OPEN', 'subpath')})")
    lines.append(f"(deny file-write* {refs('UP', 'literal')})")
    return lines, [a for kind, paths in found.items() for i, path in enumerate(paths) for a in ("-D", f"RULES_{kind}{i}={path}")]


def notice():
    """Предупреждение для сессии, которую открыли в самом репозитории правил, или None."""
    cwd = here()
    root = next((p for p in closed(cwd)[0] if inside(cwd, p)), None)
    return root and tr(f"{tilde(root)}: отсюда общие правила читают все сессии, поэтому для сессии через proxy папка только на "
                       "чтение. Правки готовь в отдельном клоне и открывай PR",
                       f"{tilde(root)}: every session reads shared rules from here, so a proxied session can only read this "
                       "folder. Make changes in a separate clone and open a PR")

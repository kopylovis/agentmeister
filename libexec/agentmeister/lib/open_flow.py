#!/usr/bin/env python3
"""Вопросы перед запуском Claude Code на одном экране: проект, сессия, режим, сеть.

Esc возвращает на шаг назад, на первом шаге отменяет все. Экран не закрывается между шагами, поэтому
меню не мигает. Зовут его главное меню (функция flow) и cli.sh (командная строка, ответ: сессия, режим, сеть и папка с новой строки).
"""
import argparse
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from menu import Quit, Screen  # noqa: E402
from mnrhlib import GIT, HOME, project_label, projects_dirs, tilde, tr  # noqa: E402
import session_defaults  # noqa: E402

SKIP = object()


def dim(text):
    return f"\x1b[2m{text}\x1b[0m"


def bold(text):
    return f"\x1b[1m{text}\x1b[0m"


def project_dirs(dev=None):
    """Проекты из всех папок проектов (или из одной dev) без скрытых папок и ссылок на соседний проект.
    Одноименные проекты из разных папок остаются оба, подпись их различает (mnrhlib.project_label)."""
    folders, seen = [], set()
    for root in ([dev] if dev else projects_dirs()):
        try:
            with os.scandir(root) as entries:
                found = [e for e in entries if not e.name.startswith(".") and e.is_dir()]
        except OSError:
            continue
        for e in found:
            # та же папка из второй папки проектов (ссылка на папку проектов, вложенные папки) только раз
            key = os.path.realpath(e.path) if not e.is_symlink() else e.path
            if key not in seen:
                seen.add(key)
                folders.append(e)
    real_folders = {os.path.realpath(e.path) for e in folders if not e.is_symlink()}
    return [e.path for e in sorted(folders, key=lambda e: (e.name.lower(), e.path))
            if not e.is_symlink() or os.path.realpath(e.path) not in real_folders]


def git_info(path):
    """(ветка, [(когда, тема)] трех последних коммитов). Не git-папка: ("", [])."""
    def git(*args):
        try:
            return subprocess.run([*GIT, "-C", path, *args], capture_output=True, text=True,
                                  timeout=5).stdout
        except (OSError, subprocess.TimeoutExpired):
            return ""
    branch = git("branch", "--show-current").strip()
    log = [line.split("\x1f", 1) for line in git("log", "-3", "--format=%cr%x1f%s").splitlines() if "\x1f" in line]
    return branch, [(when, subj) for when, subj in log]


class Projects:
    """Список проектов. git спрашивается один раз за весь проход и параллельно: 20 проектов это 40 вызовов."""

    def __init__(self):
        self.dev = ", ".join(tilde(d) for d in projects_dirs())
        self.dirs = project_dirs()
        with ThreadPoolExecutor(max_workers=8) as pool:
            self.info = list(pool.map(git_info, self.dirs))
        wide = max([10] + [len(project_label(d, self.dirs)) for d in self.dirs])
        self.items = [("~", tr("🏠 ~ (домашний каталог)", "🏠 ~ (home folder)"))]
        for d, (branch, log) in zip(self.dirs, self.info):
            name = project_label(d, self.dirs)
            last = log[0][0] if log else ""
            # одноименный проект из другой папки выбирается по пути, имя тут не однозначно
            key = os.path.basename(d) if name == os.path.basename(d) else d
            self.items.append((key, f"📁 {name:<{wide}}  {(branch or '-')[:18]:<18}  {last}"))

    def describe(self, i, w):
        if i == 0:
            return [bold(tr("Домашняя папка", "Home folder")), "~", "", tr("Сессия откроется вне проекта.", "Open a session outside a project.")]
        d = self.dirs[i - 1]
        branch, log = self.info[i - 1]
        lines = [bold(os.path.basename(d)), tilde(d)]
        if branch:
            lines.append(tr(f"ветка {branch}", f"branch {branch}"))
        if not log:
            return lines + ["", tr("Нет истории Git", "No Git history")]
        lines += ["", dim(tr("ПОСЛЕДНИЕ КОММИТЫ", "RECENT COMMITS"))]
        for when, subj in log:
            lines += [when, "  " + subj]
        return lines

    def pick(self, screen, current):
        default = 1 if current is None else (0 if current == HOME else
                                             (self.dirs.index(current) + 1 if current in self.dirs else 1))
        i = screen.pick(self.items, title=tr(f"Проекты в {self.dev}", f"Projects in {self.dev}"), default=default,
                        describe=self.describe, start=0)
        if i is None:
            return None
        return HOME if i == 0 else self.dirs[i - 1]


def mode_options():
    hint = dim(tr("БЕЗ ВОПРОСА", "COMMAND"))
    awake = tr("Mac не уснет во время сессии. Экран может погаснуть.",
               "Keep the Mac awake during the session. The display can still sleep.")
    lid = tr("Для работы Claude с закрытой крышкой на батарее включи agentmeister lid.",
             "Use agentmeister lid to keep Claude running on battery with the lid closed.")
    normal = tr("Обычная сессия", "Normal session")
    return [
        ("caffeinate", "☕ caffeinate", [bold("caffeinate"), "", awake, "", lid, "", hint, "agentmeister ... -k"]),
        ("normal", tr("🌙 обычная", "🌙 normal"), [bold(normal), "", tr("Mac засыпает по своим настройкам.",
                    "The Mac follows its sleep settings."), "", hint, "agentmeister ... -n"]),
    ]


def proxy_subs():
    """(все подписки, подписки каскада по порядку)."""
    try:
        import proxy
        return (proxy.sub_names(), proxy.cascade_subs()) if proxy.configured() else ([], [])
    except Exception:
        return [], []


def network_options(harness, subs=None, cascade=None):
    if harness == "claude":
        detail = tr("Запросы Claude к Anthropic идут через mihomo. При обрыве proxy они завершаются ошибкой. "
                    "SSH и локальные сервисы доступны.",
                    "Claude connects to Anthropic through mihomo. Requests fail if the proxy goes down. "
                    "SSH and local services remain available.")
    else:
        detail = tr("Сессия и ее дочерние процессы могут подключаться только к порту mihomo. "
                    "При обрыве proxy запросы завершаются ошибкой. Прямой SSH заблокирован.",
                    "The session and its child processes can connect only to the mihomo port. "
                    "Requests fail if the proxy goes down. Direct SSH is blocked.")
    direct, proxy = tr("Напрямую", "Direct"), tr("Через proxy", "Through proxy")
    hint = dim(tr("БЕЗ ВОПРОСА", "COMMAND"))
    if subs is None:
        subs, cascade = proxy_subs()
    cascade = subs if cascade is None else cascade
    options = [
        ("direct", f"🔌 {direct}", [bold(direct), "", tr("Сессия подключается напрямую.", "Connect directly."),
                                    "", hint, "agentmeister ... -d"]),
    ]
    if len(subs) < 2:
        return options + [("vps", f"🌐 {proxy}", [bold(proxy), "", detail, "", hint, "agentmeister ... -x"])]
    chain = tr(f"Подписки по очереди: {', '.join(cascade)}. Следующая берется, когда в прошлой нет живых серверов.",
               f"Subscriptions in order: {', '.join(cascade)}. The next one is used when the previous has no live servers.")
    options.append(("vps", f"🌐 {proxy}, {tr('по очереди', 'in order')}",
                    [bold(proxy), "", chain, "", detail, "", hint, "agentmeister ... -x"]))
    for name in subs:
        only = tr(f"Только серверы подписки {name}, без перехода на другие.",
                  f"Only servers from {name}, no switching to other subscriptions.")
        options.append((f"vps:{name}", f"🌐 {proxy}, {tr('только', 'only')} {name}",
                        [bold(f"{proxy}: {name}"), "", only, "", detail, "", hint, f"agentmeister ... -x {name}"]))
    return options


def choose(screen, options, title, current):
    keys = [k for k, _, _ in options]
    i = screen.pick([(f"{k} {label}", label) for k, label, _ in options], title=title,
                    default=keys.index(current) if current in keys else 0,
                    describe=lambda i, w: options[i][2])
    return None if i is None else keys[i]


def proxy_ready():
    try:
        import proxy
        return proxy.configured()
    except Exception:
        return False


def flow(screen, dir=None, ask_session=True, mode=None, net=None, harness="claude"):
    """Пройти недостающие шаги. Ответ: {"dir", "sid", "mode", "net"} или None, если Esc на первом шаге.
    sid: "new" или id сессии. Шаги без вопроса (сессий нет) Esc тоже перескакивает."""
    import proxy
    if harness == "codex":
        from codex_sessions import session_list
    else:
        from claude_sessions import session_list
    steps = []
    if dir is None:
        steps.append("project")
    if ask_session:
        steps.append("session")
    if mode is None:
        steps.append("mode")
    if net is None and proxy_ready():
        steps.append("net")
    state = {"dir": dir, "sid": "new", "mode": mode or session_defaults.open_mode(), "net": net or "direct"}
    if "net" in steps:
        # подписку, которую с тех пор удалили, заменяет каскад по оставшимся
        remembered = proxy.last()
        keys = [k for k, _, _ in network_options(harness)]
        # в режиме ask курсор на proxy по очереди, а выбор не запоминается: спросим и в следующий раз
        state["net"] = remembered if remembered in keys else "vps" if remembered.startswith("vps") or \
            remembered == proxy.ASK else "direct"
    projects, session_lists, skipped, k = None, {}, {}, 0
    while k < len(steps):
        step = steps[k]
        if step == "project":
            projects = projects or Projects()
            got = projects.pick(screen, state["dir"])
        elif step == "session":
            if state["dir"] not in session_lists:
                session_lists[state["dir"]] = session_list(state["dir"])
            found = session_lists[state["dir"]]
            if not found:
                state["sid"] = "new"
                got = SKIP
            else:
                items, describe, title, ss = found
                ids = ["new"] + [x["id"] for x in ss]
                i = screen.pick(items, title=title, describe=describe, start=0,
                                default=ids.index(state["sid"]) if state["sid"] in ids else 0)
                got = None if i is None else ids[i]
        elif step == "mode":
            got = choose(screen, mode_options(), tr(f"Режим сессии в {tilde(state['dir'])}",
                                                   f"Session mode in {tilde(state['dir'])}"), state["mode"])
        else:
            got = choose(screen, network_options(harness), tr("Сеть", "Network"), state["net"])
        if got is None:
            k -= 1
            while k >= 0 and skipped.get(k):
                k -= 1
            if k < 0:
                return None
            continue
        skipped[k] = got is SKIP
        if got is not SKIP:
            state[{"project": "dir", "session": "sid"}.get(step, step)] = got
        k += 1
    if "net" in steps and proxy.last() != proxy.ASK:
        proxy.remember(state["net"])
    return state


def command(state, harness="claude"):
    """Аргументы agentmeister, которые запустят выбранное без вопросов."""
    net = state["net"]
    args = ["root" if state["dir"] == HOME else state["dir"],
            "-k" if state["mode"] == "caffeinate" else "-n"] + \
        (["-x"] if net == "vps" else [f"--proxy={net[4:]}"] if net.startswith("vps:") else ["-d"])
    if harness == "codex":
        resume = codex_resume_args(state["sid"], state["dir"])
        return ["--harness", "codex"] + args + (["--", *resume] if resume else ["--new"])
    return args + (["--new"] if state["sid"] == "new" else ["--", "--resume", state["sid"]])


def codex_resume_args(sid, cwd):
    if sid == "new":
        return []
    if sid == "resume":
        return ["resume"]
    return ["resume", "-C", cwd, sid]


def main(argv=None):
    p = argparse.ArgumentParser(description="вопросы перед запуском; ответ: сессия, режим, сеть, папка по строке")
    p.add_argument("--dir")
    p.add_argument("--no-session", action="store_true")
    p.add_argument("--mode", choices=("caffeinate", "normal"))
    p.add_argument("--net")
    a = p.parse_args(argv)
    screen = Screen()
    try:
        state = flow(screen, a.dir, not a.no_session, a.mode, a.net)
    except Quit:
        state = None
    finally:
        screen.close()
    if state is None:
        return 130
    # папка последней: перевод строки в ее имени не сойдет за ответ про сеть
    print("\n".join([state["sid"], state["mode"], state["net"], state["dir"]]))
    return 0


if __name__ == "__main__":
    sys.exit(main())

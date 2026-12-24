"""Открытые сессии Claude Code: agentmeister ps показывает их и переводит во вкладку, restore открывает заново
те, что были открыты, когда Mac перезагрузился или Claude Code упал.

SessionStart (хук notice) записывает каждую сессию в ~/.cache/agentmeister/open/<id>.json: папку, терминал, вкладку,
caffeinate, прокси, строгость и флаги запуска. SessionEnd (хук session-end) убирает запись. Запись, у которой процесса
больше нет, значит, что сессия закрылась не сама.

Хук сессии через proxy идет в ее песочнице, и запись могла написать сама сессия. Поэтому хук вне песочницы кладет
рядом расписку в папке состояния proxy (OPEN_VOUCHES), куда песочница писать не может. Запись без расписки restore
проверяет по тому же правилу, что и перезапуск (launch_policy): только через proxy, не слабее строгостью, чем
запускалась сессия, и без флагов, ослабляющих защиту, если с ними ее не запускали. Запуск называет сама запись
(launch), а верно ли, видно по подписи в папке этого запуска: положить ее могла только его сессия (restart_job.sign).
Терминалу из записи верить нельзя: сессия вписала бы туда вкладку с другими правами.
"""
import json
import os
import re
import shlex
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import (CACHE, CLAUDE_HOME, CM, OK, WARN, confirm, paint, run, tilde, tr, whole, working_copy,  # noqa: E402
                     write_json)
import launch_policy  # noqa: E402
import restart_job  # noqa: E402
import session_signals  # noqa: E402

OPEN = os.path.join(CACHE, "open")
OPEN_VOUCHES = os.path.join(restart_job.PROXY_STATE, "open-ok")
# Спящие вкладки приложения (AsleepTab): процесса у них нет, поэтому в реестре Claude Code их не найти.
ASLEEP = os.path.join(restart_job.PROXY_STATE, "asleep.json")
UUID_RE = re.compile(r"^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
KEEP_DAYS = 30
STATUS = {"waiting": (("ждет тебя", "waiting"), "33"), "busy": (("работает", "working"), "36"),
          "idle": (("свободна", "idle"), "2"), "shell": (("свободна", "idle"), "2"), "asleep": (("спит", "asleep"), "2")}
USAGE = """agentmeister ps              открытые сессии Claude Code: статус, проект, название, память; выбрать и перейти во вкладку
agentmeister ps -l           только список
agentmeister restore [-y]    открыть заново сессии, которые были открыты, когда Mac выключился или Claude упал"""
USAGE_EN = """agentmeister ps              open Claude Code sessions: state, project, name, memory; pick one to switch to its tab
agentmeister ps -l           list only
agentmeister restore [-y]    reopen sessions that were open when the Mac shut down or Claude crashed"""


def record_path(sid):
    return os.path.join(OPEN, sid + ".json")


def remember(sid, cwd, pid, tty, bundle, proxy, strict=False):
    """Из хука SessionStart, в фоне: caffeinate и флаги читаются из процесса Claude."""
    from claude_proc import argv_of, caffeinate_args, drop_name, resume_flags
    flags = drop_name(resume_flags(argv_of(pid)[1:]))
    os.makedirs(OPEN, exist_ok=True)
    record = {"sid": sid, "cwd": cwd, "pid": pid, "tty": tty, "bundle": bundle, "proxy": proxy,
              "strict": bool(strict and proxy), "caffeinate": caffeinate_args(pid) is not None, "flags": flags,
              "at": time.time()}
    launch = os.environ.get(restart_job.LAUNCH_VAR)
    if proxy and launch:
        record["launch"] = launch
    write_json(record_path(sid), record)
    try:
        restart_job.write_private(os.path.join(OPEN_VOUCHES, os.path.basename(sid)), {"sha": restart_job.digest(record)})
    except OSError:
        # из песочницы proxy папка расписок закрыта, открыта только папка этого запуска
        restart_job.sign(sid, record)


def forget(sid):
    session_signals.forget(sid)
    try:
        with open(record_path(sid)) as f:
            launch = json.load(f).get("launch")
    except (OSError, ValueError, AttributeError):
        launch = None
    for path in (record_path(sid), os.path.join(OPEN_VOUCHES, os.path.basename(sid)), restart_job.signature(launch, sid)):
        try:
            if path:
                os.remove(path)
        except OSError:
            pass


def vouched(r):
    """Запись написана не из песочницы: рядом расписка с ее sha256."""
    data = restart_job.read_private(os.path.join(OPEN_VOUCHES, os.path.basename(str(r.get("sid") or ""))))
    return bool(data) and data.get("sha") == restart_job.digest(r)


def launch_plan(r):
    """Как открыть запись заново: launch_policy.Launch или Refused. Запись без расписки могла написать сессия из
    песочницы, поэтому ее сверяют с записью лаунчера о ее запуске."""
    flags = r.get("flags") if isinstance(r.get("flags"), list) else []
    request = {"proxy": r.get("proxy") or False, "strict": r.get("strict") is True, "flags": flags}
    ok = vouched(r)
    record = None if ok else launcher_record(r)
    return launch_policy.decide(request, record, ok, proxy_ready=os.path.isfile(restart_job.PROXY_CONFIG))


def launcher_record(r):
    """Запись лаунчера о запуске, который назван в записи сессии и подписан ею, или None. Сессия, открытая прежней
    версией, запуска не знает, тогда годится запись вкладки, но тоже только от прежней версии."""
    launch, tty = r.get("launch"), r.get("tty")
    if launch is not None:
        return restart_job.launch_record(launch=launch) if restart_job.signed(launch, str(r.get("sid") or ""), r) else None
    record = restart_job.launch_record(tty) if isinstance(tty, str) and tty else None
    return record if record is None or record["launch"] is None else dict(record, foreign=True)


def alive(pid, sid):
    """Процесс жив и это та же сессия: после перезагрузки pid мог достаться другой программе."""
    try:
        with open(os.path.join(CLAUDE_HOME, "sessions", f"{int(pid)}.json")) as f:
            info = json.load(f)
        os.kill(int(pid), 0)
    except (OSError, ValueError, TypeError, OverflowError):
        return False
    return info.get("sessionId") == sid


def records():
    out = []
    try:
        names = [n for n in os.listdir(OPEN) if n.endswith(".json")]
    except OSError:
        return out
    for name in names:
        path = os.path.join(OPEN, name)
        try:
            with open(path) as f:
                r = json.load(f)
        except (OSError, ValueError):
            continue
        if not isinstance(r, dict) or time.time() - r.get("at", 0) > KEEP_DAYS * 86400:
            forget(name[:-5])
            continue
        out.append(r)
    return out


def live():
    """Сессии из реестра Claude Code (~/.claude/sessions/<pid>.json), у которых жив процесс."""
    folder = os.path.join(CLAUDE_HOME, "sessions")
    try:
        names = [n for n in os.listdir(folder) if n.endswith(".json")]
    except OSError:
        return []
    found = []
    for name in names:
        try:
            with open(os.path.join(folder, name)) as f:
                s = json.load(f)
            pid = int(s.get("pid") or 0)
            if pid <= 0:
                continue
            os.kill(pid, 0)
        except (OSError, ValueError, TypeError, OverflowError):
            continue
        found.append(s)
    return sorted(found, key=lambda s: (s.get("status") != "waiting", -(s.get("statusUpdatedAt") or 0)))


def app_runs(pid):
    """Приложение, которое записало спящие вкладки, еще работает. После сбоя файл остается, а pid мог достаться другой
    программе."""
    from claude_proc import proc_argv
    if type(pid) is not int or pid <= 1:
        return False
    return os.path.basename((proc_argv(pid) or [""])[0]) == "Agentmeister"


def asleep(skip=()):
    """Спящие вкладки приложения в том же виде, что записи live(). skip: сессии, которые уже идут."""
    data = restart_job.read_private(ASLEEP) or {}
    tabs = data.get("tabs")
    if not isinstance(tabs, list) or not app_runs(data.get("app")):
        return []
    out = []
    for t in tabs:
        if not isinstance(t, dict):
            continue
        tab, sid, since = t.get("tab"), t.get("session"), t.get("since")
        if not all(isinstance(v, str) and UUID_RE.match(v) for v in (tab, sid)) or sid in skip:
            continue
        name, cwd = (shown(v) if isinstance(v, str) else "" for v in (t.get("title"), t.get("cwd")))
        out.append({"status": "asleep", "sessionId": sid, "tab": tab, "name": name, "cwd": cwd,
                    "statusUpdatedAt": since * 1000 if isinstance(since, (int, float)) else None})
    return out


def memory(s):
    """Память сессии для списка: «612 МБ», пусто, если ее не узнать или вкладка спит."""
    from claude_proc import memory_of
    size = memory_of(s["pid"]) if s.get("pid") else None
    if not size:
        return ""
    if size >= 1e9:
        gb = f"{size / 1e9:.1f}"
        return tr(gb.replace(".", ",") + " ГБ", gb + " GB")
    return tr(f"{max(1, round(size / 1e6))} МБ", f"{max(1, round(size / 1e6))} MB")


def status(s):
    """Подпись состояния на языке интерфейса и цвет."""
    if session_signals.failed(s):
        return tr("ошибка", "error"), "31"
    names, code = STATUS.get(s.get("status"), (None, ""))
    return (tr(*names) if names else str(s.get("status") or "?")), code


def ago(ms):
    if not isinstance(ms, (int, float)):
        return ""
    sec = max(0, time.time() - ms / 1000)
    if sec < 60:
        return tr(f"{int(sec)} с", f"{int(sec)} s")
    if sec < 3600:
        return tr(f"{int(sec // 60)} мин", f"{int(sec // 60)} min")
    return tr(f"{int(sec // 3600)} ч", f"{int(sec // 3600)} h")


def title(s):
    name = s.get("name") if isinstance(s.get("name"), str) else ""
    return whole(name) or tr("без названия", "untitled")


def rows(sessions):
    """Строки списка с колонкой памяти. Если памяти не видно ни у одной сессии, колонки нет."""
    sizes = [memory(s) for s in sessions]
    return [row(s, size if any(sizes) else None) for s, size in zip(sessions, sizes)]


def row(s, size=None):
    label, code = status(s)
    folder = os.path.basename(str(s.get("cwd") or "").rstrip("/")) or "~"
    since, failed = ago(s.get("statusUpdatedAt")), session_signals.failed(s)
    waits = None if failed else session_signals.pending(s)
    more = (session_signals.reason(failed), "31") if failed else (session_signals.waiting_for(waits) if waits else "", "2")
    return (f"{paint(label.ljust(10), code)} {folder[:22].ljust(22)} {title(s)[:40].ljust(40)} "
            f"{'' if size is None else size.rjust(7) + '  '}{paint(since, '2')}" + (" " + paint(*more) if more[0] else ""))


def shared_copies(sessions):
    """Рабочие копии, где открыто больше одной сессии: [(корень, сессии)]. Сравниваются корни, а не проекты: у worktree
    и подмодуля файлы и ветка свои."""
    found = {}
    for s in sessions:
        root = working_copy(s.get("cwd")) if s.get("cwd") else None
        try:
            st = os.stat(root) if root else None
        except OSError:
            st = None
        if st:  # один и тот же путь бывает записан разными буквами
            found.setdefault((st.st_dev, st.st_ino), (root, []))[1].append(s)
    return [(root, group) for root, group in found.values() if len(group) > 1]


def shared_line(root, group, limit=3):
    names = ", ".join(tr(f"«{t}»", f'"{t}"') for t in (shown(title(s))[:40] for s in group[:limit]))
    if len(group) > limit:
        names += tr(f" и еще {len(group) - limit}", f" and {len(group) - limit} more")
    return tr(f"В {shown(tilde(root))} открыто сразу {len(group)}: {names}. Файлы и ветка у них общие.",
              f"{len(group)} sessions share {shown(tilde(root))}: {names}. They have the same files and branch.")


def tty_of(pid):
    from claude_proc import ps
    tty = ps("tty", int(pid))
    return "/dev/" + tty if tty and "?" not in tty and not tty.startswith("/dev/") else tty


def jump(s):
    import notify
    if s.get("tab"):  # спящая вкладка приложения
        return notify.focus_app(s["tab"], s["sessionId"]) == 0
    rec = next((r for r in records() if r.get("sid") == s.get("sessionId")), {})
    tty = rec.get("tty") or tty_of(s["pid"])
    bundles = [rec["bundle"]] if rec.get("bundle") else list(notify.TERMINALS)
    for bundle in bundles:
        term = notify.TERMINALS.get(bundle)
        if term and tty and notify.osascript(notify.FOCUS[term], tty) == "ok":
            return True
    return False


def ps_cmd(args):
    running = live()
    sessions = running + asleep(skip=[s.get("sessionId") for s in running])
    if not sessions:
        print(tr("Открытых сессий Claude Code нет.", "No open Claude Code sessions."))
        return 0
    if "-l" in args or not (sys.stdin.isatty() and sys.stdout.isatty()):
        for line in rows(sessions):
            print(line)
        for root, group in shared_copies(running):
            print(f"{WARN} {shared_line(root, group)}")
        return 0
    from menu import pick
    heading = tr(f"Открытые сессии ({len(sessions)})", f"Open sessions ({len(sessions)})")
    shared = ", ".join(f"{shown(os.path.basename(root))} ({len(group)})" for root, group in shared_copies(running))
    if shared:
        heading += tr(f", в одной папке: {shared}", f", in the same folder: {shared}")
    at = pick([(str(i), line) for i, line in enumerate(rows(sessions))], title=heading + ":", esc=tr("выход", "quit"))
    if at is None:
        return 0
    if not jump(sessions[at]):
        where = tilde(sessions[at].get('cwd') or '?')
        print(f"{WARN} " + tr(f"не нашел вкладку этой сессии; она в {where}", f"tab of this session not found; it is in {where}"))
    return 0


def status_cmd():
    from claude_proc import CLAUDE_BIN

    binary = shutil.which(CLAUDE_BIN)
    if not binary:
        print(tr("Claude Code отсутствует в PATH.", "Claude Code is missing from PATH."))
        return 1
    version = run([binary, "--version"], timeout=5).strip().split()
    print("Claude Code" + (f" {version[0]}" if version else ""))
    sessions = live()
    print(tr(f"Открытых сессий {len(sessions)}", f"Open sessions {len(sessions)}"))
    for session in sessions:
        print(row(session))
    return 0


def lost():
    """Записи сессий, которые были открыты, но закрылись не сами: процесса нет, переписка на месте."""
    from session_store import by_id
    out = []
    for r in records():
        sid = r.get("sid")
        if not sid or alive(r.get("pid"), sid):
            continue
        if not by_id(sid, meta=False):
            forget(sid)
            continue
        out.append(r)
    return sorted(out, key=lambda r: r.get("at", 0))


def reopen(r):
    import claude_open
    if not claude_open.trusted(r["cwd"]):
        where = tilde(r["cwd"])
        return tr(f"Открой Claude Code в {where} и подтверди доверие к папке перед восстановлением.",
                  f"Open Claude Code in {where} and trust the folder before restoring."), True
    import proxy as proxy_lib
    try:
        plan = launch_plan(r)
    except launch_policy.Refused:
        plan = None
    if plan is None or plan.proxy and not proxy_lib.configured():
        return tr(f"Сессия {r['sid'][:8]} шла через proxy, а он не настроен. Открой ее сам: "
                  f"agentmeister sessions resume {r['sid']}",
                  f"Session {r['sid'][:8]} went through the proxy, which isn't set up. Open it yourself: "
                  f"agentmeister sessions resume {r['sid']}"), True
    proxy, strict = plan.proxy, plan.strict
    groups = restart_job.flag_groups(plan.flags)
    # имя у --remote-control open_claude дает свое, по папке
    rc = any(g[0] == "--remote-control" for g in groups)
    flags = [a for g in groups if g[0] != "--remote-control" for a in g]
    saved = {name: os.environ.pop(name, None) for name in ("MNRH_PROXY", "MNRH_PROXY_SUB", "MNRH_PROXY_STRICT")}
    if proxy:
        os.environ["MNRH_PROXY"] = "1"
        if isinstance(proxy, str):
            os.environ["MNRH_PROXY_SUB"] = proxy  # сессия шла только через эту подписку
        if strict:
            os.environ["MNRH_PROXY_STRICT"] = "1"
    try:
        return claude_open.open_claude({"placement": "window", "path": r["cwd"], "mode": "caffeinate" if r.get("caffeinate") else "normal",
                                        "flags": ["--resume", r["sid"]] + flags,
                                        "remote_control": rc}, CM)
    finally:
        for name, value in saved.items():
            os.environ.pop(name, None)
            if value is not None:
                os.environ[name] = value


def shown(text):
    """Текст из записи сессии для терминала: управляющие символы могли бы переписать строку списка."""
    # неразрывный пробел и склейка эмодзи (U+200D) бывают в обычных заголовках
    return "".join(" " if c.isspace() else c if c.isprintable() or c == "\u200d" else "?" for c in text)


def restore_cmd(args):
    from session_store import by_id
    todo = lost()
    if not todo:
        print(tr("Нечего восстанавливать: все сессии закрывались сами.", "Nothing to restore: every session was closed normally."))
        return 0
    print(tr(f"Были открыты и закрылись не сами ({len(todo)}):", f"Were open and did not close normally ({len(todo)}):"))
    for r in todo:
        s = (by_id(r["sid"]) or [{}])[0]
        try:
            plan = launch_plan(r)
        except launch_policy.Refused:  # об этом скажет reopen
            plan = launch_policy.Launch(True, False, [])
        mode = (("caffeinate" if r.get("caffeinate") else tr("обычная", "normal"))
                + (tr(", через proxy", ", via proxy") if plan.proxy else "")
                + ("" if not plan.proxy else ", strict" if plan.strict else tr(", без строгого режима", ", not strict")))
        print(f"  {shown(r['sid'][:8])}  {shown(tilde(r.get('cwd') or '?')):30} {shown(s.get('title') or '')[:40]:40} {mode}")
        loose = [a for g in restart_job.flag_groups(plan.flags) if not launch_policy.allowed(g) for a in g]
        if loose:
            print(f"            {paint(shown(tr('с флагами', 'with flags') + ' ' + shlex.join(loose)), '33')}")
        for note in plan.notes:
            print(f"            {paint(shown(note), '2')}")
    if not confirm(tr("Открыть их заново, каждую в своем окне?", "Open them again, each in its own window?"), "-y" in args):
        return 0
    bad = 0
    for r in todo:
        text, err = reopen(r)
        print(f"{WARN if err else OK} {text}")
        bad += bool(err)
        if not err:
            forget(r["sid"])
    return 1 if bad else 0


def main(argv):
    cmd, args = (argv[0] if argv else "ps"), argv[1:]
    if cmd == "status":
        if args in (["-h"], ["--help"]):
            print("agentmeister --harness claude status")
            return 0
        return status_cmd()
    if cmd in ("-h", "--help", "help") or "-h" in args:
        print(tr(USAGE, USAGE_EN))
        return 0
    if cmd == "restore":
        return restore_cmd(args)
    return ps_cmd(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

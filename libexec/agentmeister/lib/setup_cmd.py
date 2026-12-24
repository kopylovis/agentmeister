"""Настройка команд, хуков и MCP для Claude Code."""
import json
import os
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CLAUDE_HOME, CM, HOME, PROMPTSILL_HINT, ROOT, STATUS_CMD, is_hook, promptsill_path, tilde, tr, write_text  # noqa: E402
from claude_proc import CLAUDE_BIN  # noqa: E402
import claude_settings  # noqa: E402
from mcp_server import MCP_NAME, READ_ONLY, tools  # noqa: E402
from slash import EXTRA_COMMANDS, EXTRA_SLASH, FORGET_SLASH, FRESH_SLASH, SLASH, SLIM_SLASH  # noqa: E402

COMMANDS = os.path.join(CLAUDE_HOME, "commands")
COMMAND_FILE = os.path.join(COMMANDS, "restart.md")
FORGET_FILE = os.path.join(COMMANDS, "forget.md")
FRESH_FILE = os.path.join(COMMANDS, "fresh.md")
OLD_FORGET_FILE = os.path.join(COMMANDS, "forget-session.md")
SLIM_FILE = os.path.join(COMMANDS, "slim.md")
SETTINGS = claude_settings.PATH
# Так MCP-сервер назывался, пока claudemeister был частью mnrh (mnrh claude mcp). setup его убирает.
OLD_MCP_NAMES = ("mnrh", "claudemeister")
# Строка хука перезапуска в ~/.zshrc: новая, до переименования в agentmeister и та, что ставил mnrh
ZSH_MARKERS = ("share/agentmeister/restart.zsh", "share/claudemeister/restart.zsh", "share/mnrh/restart.zsh")
ZSHRC = os.path.join(os.environ.get("ZDOTDIR") or HOME, ".zshrc")
CODEX_SETUP = "agentmeister --harness codex setup"
# Шаги для самого Claude Code. Остальные (уведомления, прокси, promptsill) нужны и тем, у кого только Codex или другой агент
NEED_CLAUDE = {"commands", "hooks", "mcp"}


# Файл команды наш, если вызывает agentmeister или его прежние имена. Свою /todo.md или /ask.md пользователя
# setup не перезаписывает и setup --remove не удаляет.
OURS = re.compile(r"agentmeister|claudemeister|\bmnrh\b")


def command_is_ours(path):
    try:
        with open(path) as f:
            return bool(OURS.search(f.read()))
    except FileNotFoundError:
        return True
    except OSError:
        return False


def is_zsh_hook(line):
    return any(m in line for m in ZSH_MARKERS)


def lost_zsh_hook(lines):
    """Файл, к которому ведут строки хука в ~/.zshrc, если его больше нет: agentmeister переехал или его удалили."""
    files = [re.search(r'\bsource\s+"([^"]+)"', l) for l in lines if is_zsh_hook(l)]
    paths = [os.path.expanduser(m.group(1)) if m else None for m in files]
    return paths[-1] if paths and not any(p is None or os.path.exists(p) for p in paths) else None


def hook_file():
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__)))))
    m = re.match(r"(.*)/Cellar/(agentmeister|claudemeister)/[^/]+/(.*)", root)
    if m:
        root = f"{m.group(1)}/opt/{m.group(2)}/{m.group(3)}"
    return os.path.join(root, "share", "agentmeister", "restart.zsh")


def zshrc_lines():
    """Строки ~/.zshrc. Пусто, только если файла нет: нечитаемый файл, принятый за пустой, setup перезаписал бы."""
    try:
        with open(ZSHRC, encoding="utf-8", errors="surrogateescape", newline="") as f:
            return f.read().splitlines(keepends=True)
    except FileNotFoundError:
        return []


def write_zshrc(lines):
    write_text(ZSHRC, "".join(lines))


def install_restart_hook():
    hook = hook_file()
    line = f'[ -f "{hook}" ] && source "{hook}"\n'
    lines = zshrc_lines()
    if line in lines:
        print("✓ " + tr(f"хук перезапуска уже в {tilde(ZSHRC)}", f"restart hook already in {tilde(ZSHRC)}"))
        return
    lines = [l for l in lines if not is_zsh_hook(l)]
    if lines and not lines[-1].endswith("\n"):
        lines[-1] += "\n"
    write_zshrc(lines + [line])
    print("✓ " + tr(f"хук перезапуска → {tilde(ZSHRC)} (работает в новых вкладках терминала)",
                    f"restart hook → {tilde(ZSHRC)} (works in new terminal tabs)"))


def rename_rule(rule, names):
    for name in names:
        prefix = f"mcp__{name}"
        if rule == prefix or rule.startswith(prefix + "__"):
            return "mcp__" + MCP_NAME + rule[len(prefix):]
    if "claudemeister" in names:
        return re.sub(r"^Bash\(claudemeister(?=[ ):])", "Bash(agentmeister", rule)
    return rule


def notice_hook(install, rename_rules=()):
    """Хуки, разрешения и строка состояния в settings.json. False, если файл не читается и остался как был."""
    try:
        settings = claude_settings.load()
    except ValueError as e:
        print("✗ " + tr(f"{tilde(SETTINGS)} не читается как JSON ({e}), хуки Claude Code не трогаю",
                        f"{tilde(SETTINGS)} isn't valid JSON ({e}), leaving the Claude Code hooks alone"))
        return False
    claude_settings.ensure_hooks(settings, install)
    retention = install and claude_settings.ensure_retention(settings)
    line = settings.get("statusLine")
    command = claude_settings.statusline_command(settings)
    ours = is_hook(command, STATUS_CMD) or "promptsill" in command
    promptsill = promptsill_path()
    # без promptsill заглушка statusline остается, но уже agentmeister, а не mnrh claude
    claude_settings.ensure_statusline(settings, promptsill, install)
    status_note = (tr("! строка состояния: у тебя уже своя statusLine, не трогаю",
                      "! status line: you already have your own statusLine, leaving it") if line and not ours else
                   tr("✓ строка состояния: promptsill уже стоит в statusLine",
                      "✓ status line: promptsill is already the statusLine") if "promptsill" in command else
                   tr("✓ строка состояния → statusLine (promptsill)", "✓ status line → statusLine (promptsill)") if promptsill else
                   tr(f"! строка состояния теперь отдельная программа promptsill: {PROMPTSILL_HINT}, потом снова agentmeister setup",
                      f"! the status line is now a separate program, promptsill: {PROMPTSILL_HINT}, then agentmeister setup again"))
    allow_rules = [f"mcp__{MCP_NAME}__{name}" for name in READ_ONLY]
    # разрешения старого MCP-сервера mnrh тоже убираем: инструменты теперь у agentmeister
    old_rules = {f"mcp__{server}__{name}" for server in rename_rules for name in READ_ONLY + ["mac_status", "free_memory"]}
    # инструменты, которые ушли в mnrh (mnrh deps, mnrh ram, mnrh disk): их разрешения больше не нужны
    old_rules |= {f"mcp__{MCP_NAME}__{name}" for name in ("mac_status", "free_memory", "free_disk", "deps_outdated")}
    perms = settings.setdefault("permissions", {})
    if rename_rules:
        for key in ("allow", "ask", "deny"):
            if isinstance(perms.get(key), list):
                perms[key] = list(dict.fromkeys(rename_rule(r, rename_rules) for r in perms[key]))
    allow = [r for r in perms.get("allow", []) if r not in allow_rules and r not in old_rules] + \
        (allow_rules if install else [])
    if allow:
        perms["allow"] = allow
    else:
        perms.pop("allow", None)
    if not perms:
        settings.pop("permissions")
    claude_settings.save_atomic(settings)
    if install:
        print("✓ " + tr(f"сообщения после /restart и /forget, удаление пустых сессий → хуки SessionStart и SessionEnd "
                        f"в {tilde(SETTINGS)}",
                        f"messages after /restart and /forget, removal of empty sessions → SessionStart and SessionEnd hooks "
                        f"in {tilde(SETTINGS)}"))
        print(status_note)
        print("✓ " + tr("guard: вопрос перед чтением и удалением ключей и перед необратимыми командами (reset --hard, "
                        "push --force, rm -r вне проекта…) → хук PreToolUse (agentmeister guard)",
                        "guard: a question before reading or deleting keys and before irreversible commands (reset --hard, "
                        "push --force, rm -r outside the project…) → PreToolUse hook (agentmeister guard)"))
        print("✓ " + tr("длинный вывод сборок и тестов: Claude видит выжимку, полный лог в ~/.cache/agentmeister/logs, в iTerm2 "
                        "идущая сборка подписана во вкладке → хуки PreToolUse, PostToolUse и PostToolUseFailure "
                        "(agentmeister buildlog)",
                        "long build and test output: Claude sees a digest, the full log goes to ~/.cache/agentmeister/logs, in iTerm2 "
                        "a running build is labeled in the tab → PreToolUse, PostToolUse and PostToolUseFailure hooks "
                        "(agentmeister buildlog)"))
        print("✓ " + tr("уведомления, когда Claude ждёт тебя → хуки UserPromptSubmit, Stop, StopFailure и Notification "
                        "(agentmeister notify -h)",
                        "notifications when Claude is waiting for you → UserPromptSubmit, Stop, StopFailure and Notification hooks "
                        "(agentmeister notify -h)"))
        print("✓ " + tr("humanize → хуки SessionStart, UserPromptSubmit и Stop. Включить через /humanize "
                        "или agentmeister humanize on",
                        "humanize → SessionStart, UserPromptSubmit and Stop hooks. Turn it on with /humanize "
                        "or agentmeister humanize on"))
        print("✓ " + tr(f"без вопроса о разрешении: {', '.join(READ_ONLY)} (они только читают)",
                        f"allowed without asking: {', '.join(READ_ONLY)} (they only read)"))
        days = settings.get("cleanupPeriodDays")
        print("✓ " + (tr(f"переписки хранятся {claude_settings.RETENTION_DAYS} дней вместо 30 → cleanupPeriodDays",
                         f"transcripts are kept {claude_settings.RETENTION_DAYS} days instead of 30 → cleanupPeriodDays")
                      if retention else
                      tr(f"переписки хранятся {days} дней (cleanupPeriodDays, твое значение)",
                         f"transcripts are kept {days} days (cleanupPeriodDays, your value)")))
    elif settings.get("cleanupPeriodDays") == claude_settings.RETENTION_DAYS:
        print(tr(f"Переписки и дальше хранятся {claude_settings.RETENTION_DAYS} дней: без cleanupPeriodDays в {tilde(SETTINGS)} "
                 "Claude Code удалил бы все старше 30.",
                 f"Transcripts are still kept {claude_settings.RETENTION_DAYS} days: without cleanupPeriodDays in {tilde(SETTINGS)} "
                 "Claude Code would delete everything older than 30."))
    return True


SETUP_USAGE = f"""agentmeister setup [--country DE] [--only <имя>]
    поставить команды /restart, /forget и другие, хуки Claude Code, хук zsh, MCP-сервер agentmeister
    и настроить прокси, если он еще не настроен. --country и --only уходят в agentmeister proxy setup
agentmeister setup --steps hooks,commands    только эти шаги: commands, hooks, zsh, mcp, notify-app,
    proxy, promptsill. Остальные не трогаются
agentmeister setup --yes    не спрашивать: promptsill ставится и без терминала (так ставит приложение)
agentmeister setup --path    найдет ли agentmeister новое окно терминала; если нет, показать строку для ~/.zshrc
    и дописать ее после вопроса (--yes: без вопроса). Остальное не трогается
agentmeister setup --remove    убрать настройку Claude Code
{CODEX_SETUP}    настроить хуки и MCP для Codex"""
SETUP_USAGE_EN = f"""agentmeister setup [--country DE] [--only <name>]
    install /restart, /forget and other commands, Claude Code hooks, the zsh hook, the agentmeister MCP server
    and set up the proxy if it isn't set up yet. --country and --only go to agentmeister proxy setup
agentmeister setup --steps hooks,commands    only these steps: commands, hooks, zsh, mcp, notify-app,
    proxy, promptsill. The others stay as they are
agentmeister setup --yes    don't ask: promptsill is installed without a terminal too (the app installs this way)
agentmeister setup --path    whether a new terminal window finds agentmeister; if not, show the line for ~/.zshrc
    and add it after a question (--yes: without one). Nothing else changes
agentmeister setup --remove    remove the Claude Code setup
{CODEX_SETUP}    set up hooks and MCP for Codex"""


def setup_usage():
    return tr(SETUP_USAGE, SETUP_USAGE_EN)


def setup_args(args):
    """{'remove': bool, 'yes': bool, 'path': bool, 'country': str, 'only': str, 'steps': set или None} или None
    с ошибкой в stderr."""
    import setup_steps
    opts, it = {"remove": False, "yes": False, "path": False, "country": "", "only": "", "steps": None}, iter(args)
    for a in it:
        if a in ("--remove", "--path"):
            opts[a[2:]] = True
        elif a in ("--yes", "-y"):
            opts["yes"] = True
        elif a == "--steps":
            value = next(it, "")
            steps = {s.strip() for s in value.split(",") if s.strip()}
            unknown = steps - set(setup_steps.IDS)
            if not steps or unknown:
                print(tr(f"agentmeister setup: шаги из {', '.join(setup_steps.IDS)}",
                         f"agentmeister setup: steps are {', '.join(setup_steps.IDS)}"), file=sys.stderr)
                return None
            opts["steps"] = steps
        elif a in ("--country", "--only"):
            value = next(it, "").strip()
            if not value or value.startswith("-"):
                print(tr(f"agentmeister setup: после {a} нужно значение", f"agentmeister setup: {a} needs a value")
                      + f"\n\n{setup_usage()}", file=sys.stderr)
                return None
            opts[a[2:]] = value
        else:
            print(tr(f"agentmeister setup: не знаю {a}", f"agentmeister setup: unknown option {a}")
                  + f"\n\n{setup_usage()}", file=sys.stderr)
            return None
    if opts["country"] and not re.match(r"^[A-Za-z]{2}$", opts["country"]):
        print(tr("agentmeister setup: --country ждет код страны из двух букв, например DE",
                 "agentmeister setup: --country expects a two-letter country code, e.g. DE"), file=sys.stderr)
        return None
    return opts


def mcp_get(name):
    """(подключен ли MCP-сервер name, [команда, аргументы...]) по выводу claude mcp get."""
    r = subprocess.run([CLAUDE_BIN, "mcp", "get", name], capture_output=True, text=True)
    if r.returncode != 0:
        return False, []
    command = re.search(r"^\s*Command:\s*(.+?)\s*$", r.stdout, re.M)
    args = re.search(r"^\s*Args:\s*(.*?)\s*$", r.stdout, re.M)
    return True, ([command.group(1)] if command else []) + (args.group(1).split() if args else [])


def is_our_cli(command):
    """Команда ведет на этот agentmeister, и файл на месте. Имя без пути ищем в PATH, как это делает Claude Code."""
    path = shutil.which(command or "")
    return bool(path) and os.path.realpath(path) == os.path.realpath(CM)


def mcp_is_ours(registered):
    """Запись [команда, аргументы...] под именем agentmeister ставил setup, пусть и другой установки."""
    return registered[1:] == ["mcp"] and os.path.basename(registered[0]) in ("agentmeister", "claudemeister")


def add_mcp(entry):
    subprocess.run([CLAUDE_BIN, "mcp", "add-json", "--scope", "user", MCP_NAME, json.dumps(entry)],
                   check=True, stdout=subprocess.DEVNULL)


def replace_mcp(old, entry):
    """claude mcp add-json не пишет поверх записи с тем же именем: сначала убрать. Не добавилась новая: вернуть прежнюю."""
    subprocess.run([CLAUDE_BIN, "mcp", "remove", "--scope", "user", MCP_NAME], check=True, stdout=subprocess.DEVNULL)
    try:
        add_mcp(entry)
    except (OSError, subprocess.CalledProcessError):
        add_mcp(old)
        raise


def configure_mcp(remove=False):
    config_dir = os.environ.get("CLAUDE_CONFIG_DIR") or HOME
    path = os.path.join(config_dir, ".claude.json")
    try:
        with open(path) as stream:
            servers = json.load(stream).get("mcpServers", {})
    except FileNotFoundError:
        servers = {}
    entries = {}
    names = []
    for name in (*OLD_MCP_NAMES, MCP_NAME):
        entry = servers.get(name)
        if entry is None:
            if name in OLD_MCP_NAMES:
                names.append(name)
            continue
        registered = [entry.get("command") or "", *(entry.get("args") or [])]
        if name == "mnrh":
            owned = os.path.basename(registered[0]) == "mnrh" and registered[1:] == ["claude", "mcp"]
        else:
            owned = mcp_is_ours(registered)
        if not owned:
            if name == MCP_NAME and not remove:
                raise ValueError(f"MCP {MCP_NAME} already exists with a different command")
            continue
        entries[name] = entry
        if name in OLD_MCP_NAMES:
            names.append(name)
    if not remove:
        configs = [dict(value, type="stdio", command=CM, args=["mcp"]) for value in entries.values()]
        if any(dict(config, env=config.get("env") or {}) != dict(configs[0], env=configs[0].get("env") or {})
               for config in configs[1:]):
            raise ValueError("Existing MCP registrations have different settings")
        if MCP_NAME not in entries:
            add_mcp(configs[0] if configs else {"command": CM, "args": ["mcp"], "type": "stdio"})
        elif not is_our_cli(entries[MCP_NAME]["command"]):
            # запись наша, но от прежней установки: agentmeister переехал или его там больше нет
            old = entries[MCP_NAME]
            replace_mcp(old, dict(old, type="stdio", command=CM, args=["mcp"]))
            print("✓ " + tr(f"MCP {MCP_NAME}: было {tilde(old['command'])}, теперь {tilde(CM)}",
                            f"MCP {MCP_NAME}: was {tilde(old['command'])}, now {tilde(CM)}"))
    for name in entries:
        if remove or name != MCP_NAME:
            subprocess.run([CLAUDE_BIN, "mcp", "remove", "--scope", "user", name], check=True,
                           stdout=subprocess.DEVNULL)
    return names


def setup(args):
    import setup_steps
    if any(a in ("-h", "--help", "help") for a in args):
        print(setup_usage())
        return 0
    opts = setup_args(args)
    if opts is None:
        return 2
    if opts["path"]:
        import login_path
        return login_path.add(opts["yes"])
    want = opts["steps"] or set(setup_steps.IDS)
    if not opts["remove"] and want & NEED_CLAUDE and not shutil.which(CLAUDE_BIN):
        # без claude не зарегистрировать MCP-сервер, а setup бросил бы работу на полпути с traceback
        print(tr(f"Не нашел {CLAUDE_BIN} в PATH. Для установки Claude Code запусти agentmeister --harness claude install. "
                 f"Для Codex запусти {CODEX_SETUP}.",
                 f"{CLAUDE_BIN} isn't in PATH. To install Claude Code, run agentmeister --harness claude install. "
                 f"For Codex, run {CODEX_SETUP}."), file=sys.stderr)
        return 1
    mcp_kept = False
    try:
        legacy_names = configure_mcp(opts["remove"]) if opts["remove"] or "mcp" in want else []
    except (OSError, ValueError, subprocess.CalledProcessError):
        if opts["remove"]:
            # остальное все равно снимаем: без него хуки звали бы удаленную команду при каждом событии
            mcp_kept, legacy_names = True, []
            print(tr(f"✗ MCP-сервер {MCP_NAME} остался в Claude Code. Убери его: claude mcp remove --scope user {MCP_NAME}",
                     f"✗ the {MCP_NAME} MCP server is still in Claude Code. Remove it: claude mcp remove --scope user {MCP_NAME}"),
                  file=sys.stderr)
        else:
            print(tr("Не удалось обновить регистрацию MCP agentmeister. Проверь настройки MCP пользователя.",
                     "Couldn't update the agentmeister MCP registration. Check your user MCP settings."), file=sys.stderr)
            return 1
    if opts["remove"]:
        for f in [COMMAND_FILE, FORGET_FILE, FRESH_FILE, SLIM_FILE, OLD_FORGET_FILE] + \
                [os.path.join(COMMANDS, f"{n}.md") for n in EXTRA_COMMANDS]:
            if os.path.exists(f) and command_is_ours(f):
                os.remove(f)
        hooks = notice_hook(False, legacy_names)
        lines = zshrc_lines()
        kept = [l for l in lines if not is_zsh_hook(l)]
        if kept != lines:
            write_zshrc(kept)
        print(tr("Убрал /restart, /forget, /fresh, /slim, /todo, /where, /release-notes, /parallel, /shot, /ask, "
                 "/humanize, /import-codex" + ("" if mcp_kept else f", MCP-сервер {MCP_NAME}") + f" и хук из {tilde(ZSHRC)}.",
                 "Removed /restart, /forget, /fresh, /slim, /todo, /where, /release-notes, /parallel, /shot, /ask, "
                 "/humanize, /import-codex" + ("" if mcp_kept else f", the {MCP_NAME} MCP server")
                 + f" and the hook from {tilde(ZSHRC)}."))
        # agentmeister больше не предлагает setup при запуске; вернуть все: agentmeister setup
        setup_steps.write(set(), set(setup_steps.IDS))
        return 0 if hooks and not mcp_kept else 1
    # что сделано, узнаем до записи: по /restart.md без файла состояния current() считает старые шаги сделанными
    done, skipped = setup_steps.current()
    if "commands" in want:
        os.makedirs(COMMANDS, exist_ok=True)
    if os.path.exists(OLD_FORGET_FILE):
        os.remove(OLD_FORGET_FILE)
    pages = [(COMMAND_FILE, SLASH), (FORGET_FILE, FORGET_SLASH), (FRESH_FILE, FRESH_SLASH), (SLIM_FILE, SLIM_SLASH)] + \
        [(os.path.join(COMMANDS, f"{n}.md"), EXTRA_SLASH[n]) for n in EXTRA_COMMANDS]
    for path, text in (pages if "commands" in want else []):
        name = os.path.basename(path)[:-3]
        if not command_is_ours(path):
            print(tr(f"! /{name}: в {tilde(path)} твоя команда, не трогаю",
                     f"! /{name}: {tilde(path)} is your own command, leaving it as is"))
            continue
        with open(path, "w") as f:
            f.write(text)
        print(f"✓ /{name} → {tilde(path)}")

    # до хуков: если promptsill поставится сейчас, notice_hook сразу пропишет его в statusLine
    promptsill = setup_steps.promptsill_step(opts["yes"]) if "promptsill" in want else None
    hooks = notice_hook(True, legacy_names) if "hooks" in want else None
    if "zsh" in want:
        install_restart_hook()
    if "mcp" in want:
        print(f"✓ MCP {MCP_NAME}")
    import notify
    notify_ready = notify.ensure_app() if "notify-app" in want else None
    if notify_ready is None:
        pass
    elif notify_ready:
        print("✓ " + tr(f"приложение уведомлений → {tilde(notify.AGENT.app)} (agentmeister notify test)",
                        f"notification app → {tilde(notify.AGENT.app)} (agentmeister notify test)"))
    else:
        print("✗ " + tr("не собрал приложение уведомлений: нужен swiftc (xcode-select --install)",
                        "couldn't build the notification app: swiftc is needed (xcode-select --install)"))
    proxy = setup_steps.proxy_step(opts["country"], opts["only"], opts["yes"]) if "proxy" in want else None
    results = {"proxy": proxy, "promptsill": promptsill,
               "notify-app": None if notify_ready is None else "done" if notify_ready else "failed",
               "hooks": None if hooks is None else "done" if hooks else "failed"}
    done.update(setup_steps.AUTO & want)
    for step, result in results.items():
        if result is None:
            continue
        done.discard(step)
        skipped.discard(step)
        if result == "done":
            done.add(step)
        elif result == "skipped":
            skipped.add(step)
    setup_steps.write(done, skipped, legacy_declined=False)
    if not shutil.which("agentmeister"):
        print("! " + tr(f"agentmeister нет в PATH, а /restart, /todo и другие команды вызывают его по имени. "
                        f"Поставь его: brew install kopylovis/tap/agentmeister или make install в {tilde(ROOT)}",
                        f"agentmeister isn't in PATH, and /restart, /todo and other commands call it by name. "
                        f"Install it: brew install kopylovis/tap/agentmeister or make install in {tilde(ROOT)}"))
    elif "commands" in want:
        import login_path
        lost = login_path.problem()
        if lost:
            print(f"! {lost[0]}")
    if want & NEED_CLAUDE:
        print(tr("Настройки Claude Code подхватятся при запуске новой сессии или перезапуске открытой.",
                 "Claude Code picks up the settings in a new session or after restarting an open one."))
        print(tr(f"Для Codex запусти {CODEX_SETUP}, затем подтверди хуки через /hooks.",
                 f"For Codex run {CODEX_SETUP}, then approve the hooks with /hooks."))
    return 1 if "failed" in results.values() else 0

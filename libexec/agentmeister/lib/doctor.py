"""agentmeister doctor: одной командой проверить, что все части agentmeister на месте и работают."""
import functools
import json
import os
import shlex
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import (BAD, CM, OK, PROMPTSILL_HINT, ROOT, WARN, is_hook, promptsill_path, read_config, tilde,  # noqa: E402
                     tr)
from claude_proc import CLAUDE_BIN  # noqa: E402
import claude_settings  # noqa: E402
import codex_harness  # noqa: E402

USAGE = """agentmeister doctor    проверить установку Claude Code, Codex и Antigravity, хуки, статус в iTerm2, MCP-сервер, хук zsh,
                       уведомления, promptsill, прокси, крышку, хранение переписок, скиллы. Код выхода 1, если что-то сломано"""
USAGE_EN = """agentmeister doctor    check the Claude Code, Codex and Antigravity install, hooks, iTerm2 status, MCP server, zsh hook,
                       notifications, promptsill, proxy, lid, transcript retention, skills. Exit code 1 if something is broken"""


# Проверка возвращает строки (уровень, текст) или (уровень, текст, исправление). Исправление это аргументы agentmeister,
# после которых строка уйдет: их запускает кнопка "Исправить" в приложении. Нет такой команды, нет и кнопки.
CODEX_FIX = ["--harness", "codex", "setup"]
AGY_FIX = ["--harness", "agy", "setup"]
ORI_FIX = ["--harness", "ori", "setup"]


def setup_fix(*steps):
    """Только названные шаги setup и без вопросов: остальное человек мог убрать сам."""
    return ["setup", "--yes", "--steps", ",".join(steps)]


def fields(row):
    """(уровень, текст, исправление) строки проверки; [] вместо исправления, если команды нет."""
    level, text, *fix = row
    return level, text, list(fix[0] or []) if fix else []


def run(cmd, timeout=15, stdin=None):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, input=stdin)
        return r.returncode, (r.stdout or "") + (r.stderr or "")
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, str(e)


def version():
    try:
        with open(os.path.join(ROOT, "VERSION")) as f:
            return f.read().strip()
    except OSError:
        return "?"


def other_agents():
    """Есть ли на этом Mac другой агент: тогда Claude Code человеку может быть и не нужен."""
    import agy_harness
    import ori_harness
    return any(harness.executable() for harness in (codex_harness, agy_harness, ori_harness))


def needs_claude(check):
    """Проверка того, что setup ставит в Claude Code. Без него проверять нечего, про сам Claude Code говорит check_install."""
    @functools.wraps(check)
    def wrapped():
        return check() if shutil.which(CLAUDE_BIN) else []
    return wrapped


def check_install():
    where = "Homebrew" if any(f"/Cellar/{name}/" in ROOT + "/" for name in ("agentmeister", "claudemeister")) \
        else tr(f"из папки {tilde(ROOT)}", f"from {tilde(ROOT)}")
    rows = [("ok", f"agentmeister {version()}, {where}")]
    if not shutil.which("agentmeister"):
        rows.append(("bad", tr("agentmeister нет в PATH, а команды и хуки вызывают его по имени",
                               "agentmeister isn't in PATH, but commands and hooks call it by name")))
    else:
        import login_path
        lost = login_path.problem()
        if lost:
            rows.append(("warn", lost[0], ["setup", "--path", "--yes"] if lost[1] else []))
    import mnrhlib
    if mnrhlib.LEGACY_DIRS:
        rows.append(("warn", tr("настройки лежат в ~/.config/mnrh, старой папке: agentmeister migrate в обычном терминале перенесет их",
                                "settings are in ~/.config/mnrh, the old folder: agentmeister migrate in a regular terminal moves them")))
    claude = shutil.which(CLAUDE_BIN)
    if not claude and other_agents():
        return rows + [("off", tr("Claude Code не установлен", "Claude Code isn't installed"))]
    if not claude:
        return rows + [("bad", tr(f"нет {CLAUDE_BIN} в PATH: поставь Claude Code",
                                  f"{CLAUDE_BIN} isn't in PATH: install Claude Code"))]
    code, out = run([claude, "--version"])
    rows.append(("ok", f"Claude Code {out.split()[0] if code == 0 and out.split() else '?'}"))
    return rows


@needs_claude
def check_commands():
    import setup_cmd
    from slash import EXTRA_SLASH, FORGET_SLASH, FRESH_SLASH, SLASH, SLIM_SLASH
    pages = [(setup_cmd.COMMAND_FILE, SLASH), (setup_cmd.FORGET_FILE, FORGET_SLASH),
             (setup_cmd.FRESH_FILE, FRESH_SLASH), (setup_cmd.SLIM_FILE, SLIM_SLASH)] + \
        [(os.path.join(setup_cmd.COMMANDS, f"{n}.md"), EXTRA_SLASH[n]) for n in setup_cmd.EXTRA_COMMANDS]
    missing, stale = [], []
    for path, text in pages:
        name = "/" + os.path.basename(path)[:-3]
        if not setup_cmd.command_is_ours(path):
            continue  # своя команда пользователя с тем же именем, setup ее не трогает
        try:
            with open(path) as f:
                if f.read() != text:
                    stale.append(name)
        except OSError:
            missing.append(name)
    if missing:
        return [("bad", tr(f"нет команд {', '.join(missing)}: agentmeister setup",
                           f"missing commands {', '.join(missing)}: agentmeister setup"), setup_fix("commands"))]
    if stale:
        return [("warn", tr(f"команды {', '.join(stale)} от другой версии: agentmeister setup обновит их",
                            f"commands {', '.join(stale)} are from another version: agentmeister setup updates them"),
                 setup_fix("commands"))]
    return [("ok", tr(f"команды /restart, /forget и еще {len(pages) - 2} на месте",
                      f"commands /restart, /forget and {len(pages) - 2} more in place"))]


@needs_claude
def check_settings():
    try:
        settings = claude_settings.load()
    except ValueError as e:
        return [("bad", tr(f"{tilde(claude_settings.PATH)} не читается как JSON: {e}",
                           f"{tilde(claude_settings.PATH)} doesn't parse as JSON: {e}"))]
    rows = []
    lost = claude_settings.missing(settings, exact=True)
    if lost:
        names = sorted({f"{event} {cmd}" for event, cmd, _, _ in lost})
        rows.append(("bad", tr(f"нет хуков или они старые: {', '.join(names)}. agentmeister setup поставит",
                               f"hooks missing or outdated: {', '.join(names)}. agentmeister setup installs them"),
                     setup_fix("hooks")))
    else:
        rows.append(("ok", tr("хуки Claude Code на месте", "Claude Code hooks in place")))
    days = settings.get("cleanupPeriodDays")
    if isinstance(days, int) and days >= 90:
        rows.append(("ok", tr(f"переписки хранятся {days} дней", f"transcripts kept for {days} days")))
    elif "cleanupPeriodDays" in settings:
        # свое значение setup не меняет
        rows.append(("warn", tr(f"переписки удаляются через {days} дней, поиск по сессиям их потеряет. Срок задан в "
                                f"cleanupPeriodDays в {tilde(claude_settings.PATH)}",
                                f"transcripts are deleted after {days} days and session search loses them. "
                                f"cleanupPeriodDays in {tilde(claude_settings.PATH)} sets the period")))
    else:
        rows.append(("warn", tr("переписки удаляются через 30 дней, поиск по сессиям их потеряет. agentmeister setup поставит 365",
                                "transcripts are deleted after 30 days and session search loses them. agentmeister setup sets 365"),
                     setup_fix("hooks")))
    line = claude_settings.statusline_command(settings)
    if "promptsill" in line:
        rows.append(("ok", tr("строка состояния promptsill", "promptsill status line")))
    elif line:
        rows.append(("ok", tr(f"строка состояния своя: {line[:60]}", f"custom status line: {line[:60]}")))
    elif promptsill_path():
        rows.append(("warn", tr("promptsill стоит, но statusLine пустая: promptsill install",
                                "promptsill is installed, but statusLine is empty: promptsill install"),
                     setup_fix("hooks") if not settings.get("statusLine") else []))
    else:
        import setup_steps
        rows.append(("warn", tr("строки состояния нет: brew install kopylovis/tap/promptsill && promptsill install",
                                "no status line: brew install kopylovis/tap/promptsill && promptsill install"),
                     setup_fix("promptsill", "hooks") if setup_steps.brew() and not settings.get("statusLine") else []))
    return rows


def iterm_rows(settings):
    """Хуки статуса iTerm2 в settings. До 3.7.7 iTerm2 ставил бинарник cc-status, теперь it2 handle-agent-hook.
    Пустой список, если интеграции iTerm2 с Claude Code нет."""
    old, new = set(), 0
    for _, _, cmd in claude_settings.hook_commands(settings):
        if "handle-agent-hook" in cmd:
            new += 1
            continue
        try:
            words = shlex.split(cmd)
        except ValueError:
            continue
        if words and os.path.basename(words[0]) == "cc-status":
            old.add(os.path.expanduser(words[0]))
    if not old:
        return [("ok", tr("статус в iTerm2: it2 handle-agent-hook", "iTerm2 status: it2 handle-agent-hook"))] if new else []
    fix = tr("iTerm2 > Install Claude Code Integration поставит it2 handle-agent-hook, потом снова agentmeister doctor",
             "iTerm2 > Install Claude Code Integration installs it2 handle-agent-hook, then run agentmeister doctor again")
    gone = sorted(p for p in old if not os.path.exists(p))
    if gone:
        return [("bad", tr(f"хуки iTerm2 вызывают {', '.join(map(tilde, gone))}, а файла нет. {fix}",
                           f"iTerm2 hooks call {', '.join(map(tilde, gone))}, but the file is gone. {fix}"))]
    return [("warn", tr(f"хуки iTerm2 старые, вызывают {', '.join(map(tilde, sorted(old)))}. Пока работают. {fix}",
                        f"iTerm2 hooks are old and call {', '.join(map(tilde, sorted(old)))}. They still work. {fix}"))]


@needs_claude
def check_iterm():
    try:
        return iterm_rows(claude_settings.load())
    except ValueError:
        return []  # битый settings.json уже показал check_settings


@needs_claude
def check_mcp():
    import setup_cmd
    from mcp_server import MCP_NAME
    listed, registered = setup_cmd.mcp_get(MCP_NAME)
    if not listed:
        return [("bad", tr(f"MCP-сервер {MCP_NAME} не подключен: agentmeister setup",
                           f"MCP server {MCP_NAME} isn't connected: agentmeister setup"), setup_fix("mcp"))]
    rows, fix = [], []
    if not setup_cmd.mcp_is_ours(registered):
        rows.append(("warn", tr(f"под именем {MCP_NAME} в Claude Code подключен другой MCP-сервер: {' '.join(registered)}",
                                f"another MCP server is connected in Claude Code as {MCP_NAME}: {' '.join(registered)}")))
    elif not setup_cmd.is_our_cli(registered[0]):
        fix = setup_fix("mcp")
        rows.append(("warn", tr(f"MCP-сервер подключен к {' '.join(registered)}, а не к {tilde(CM)} mcp. "
                                "agentmeister setup перепишет",
                                f"MCP server points to {' '.join(registered)}, not {tilde(CM)} mcp. "
                                "agentmeister setup rewrites it"), fix))
    req = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}) + "\n"
    code, out = run(registered or [CM, "mcp"], timeout=20, stdin=req)
    try:
        count = len(json.loads(out.splitlines()[0])["result"]["tools"])
        rows.append(("ok", tr(f"MCP-сервер {MCP_NAME} отвечает, инструментов {count}",
                              f"MCP server {MCP_NAME} responding, {count} tools")))
    except (ValueError, KeyError, IndexError):
        rows.append(("bad", tr(f"MCP-сервер не ответил на tools/list: {out.strip()[:120] or code}",
                               f"MCP server didn't answer tools/list: {out.strip()[:120] or code}"), fix))
    return rows


@needs_claude
def check_zsh():
    import setup_cmd
    lines = setup_cmd.zshrc_lines()
    lost = setup_cmd.lost_zsh_hook(lines)
    if lost:
        return [("warn", tr(f"хук перезапуска в {tilde(setup_cmd.ZSHRC)} ведет к {tilde(lost)}, а файла нет. "
                            "agentmeister setup перепишет",
                            f"the restart hook in {tilde(setup_cmd.ZSHRC)} points to {tilde(lost)}, but the file is gone. "
                            "agentmeister setup rewrites it"), setup_fix("zsh"))]
    if any(setup_cmd.is_zsh_hook(line) for line in lines):
        return [("ok", tr(f"хук перезапуска в {tilde(setup_cmd.ZSHRC)}", f"restart hook in {tilde(setup_cmd.ZSHRC)}"))]
    return [("warn", tr(f"нет хука перезапуска в {tilde(setup_cmd.ZSHRC)}: /restart вернется во вкладку только в "
                        "Terminal и iTerm2. agentmeister setup добавит",
                        f"no restart hook in {tilde(setup_cmd.ZSHRC)}: /restart returns to the tab only in "
                        "Terminal and iTerm2. agentmeister setup adds it"), setup_fix("zsh"))]


CODEX_SETUP = "agentmeister --harness codex setup"


def check_codex_mcp(config):
    entry = (config.get("mcp_servers") or {}).get(codex_harness.MCP)
    if not entry:
        return "bad", tr(f"Codex MCP не подключен. Запусти {CODEX_SETUP}",
                         f"Codex MCP isn't connected. Run {CODEX_SETUP}"), CODEX_FIX
    if not entry.get("enabled", True):
        return "bad", tr(f"Codex MCP выключен: enabled = false у {codex_harness.MCP} в config.toml",
                         f"Codex MCP is off: enabled = false for {codex_harness.MCP} in config.toml")
    command = shutil.which(entry.get("command") or "")
    if not command or os.path.realpath(command) != os.path.realpath(CM) or entry.get("args") != codex_harness.MCP_ARGS:
        # запись от прежней установки setup переписывает, чужую с тем же именем не трогает
        ours = os.path.basename(entry.get("command") or "") == "agentmeister" and entry.get("args") in (codex_harness.MCP_ARGS, ["mcp"])
        return "warn", tr("Codex MCP указывает на другую команду.", "Codex MCP points to another command."), CODEX_FIX if ours else []
    req = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}) + "\n"
    code, out = run([command, *codex_harness.MCP_ARGS], timeout=5, stdin=req)
    try:
        tools = json.loads(out.splitlines()[0])["result"]["tools"]
        if code == 0 and isinstance(tools, list) and tools:
            return "ok", tr(f"Codex MCP отвечает, инструментов {len(tools)}", f"Codex MCP responding, {len(tools)} tools")
    except (IndexError, ValueError, KeyError, TypeError):
        pass
    return "bad", tr("Codex MCP не ответил на tools/list.", "Codex MCP didn't answer tools/list.")


def check_codex_hooks(hooks, name="humanize-hook"):
    label = "Codex " + name.removesuffix("-hook")
    events = codex_harness.HOOK_COMMANDS[name]
    if hooks is None:
        count = codex_harness.configured_hooks(name)
        if count is not None and count < len(events):
            return "bad", tr(f"{label}, настроено {count} из {len(events)} хуков. Запусти {CODEX_SETUP}.",
                             f"{label}, {count} of {len(events)} hooks installed. Run {CODEX_SETUP}."), CODEX_FIX
        shown = count if count is not None else '?'
        return "warn", tr(f"{label}, настроено {shown} из {len(events)} хуков. Статус доверия виден в /hooks.",
                          f"{label}, {shown} of {len(events)} hooks set up. Trust status is in /hooks.")
    count = 0
    missing = []
    for event in events:
        event_name = event[0].lower() + event[1:]
        handlers = [hook for hook in hooks if hook.get("eventName") == event_name
                    and codex_harness.covers_tools(name, hook.get("matcher")) and is_hook(hook.get("command"), name)
                    and not claude_settings.lost_program(hook["command"])
                    and not (codex_harness.requires_sync(name, event) and hook.get("async"))]
        if not handlers:
            missing.append(event)
        elif any(h.get("enabled") and h.get("trustStatus") == "trusted" for h in handlers):
            count += 1
    if count != len(events):
        fix = (tr(f"Запусти {CODEX_SETUP} для {', '.join(missing)}, затем открой /hooks.",
                  f"Run {CODEX_SETUP} for {', '.join(missing)}, then open /hooks.") if missing else
               tr("Проверь этот хук в /hooks.", "Review this hook in /hooks."))
        # доверие к хуку дает только человек в /hooks
        return "bad", tr(f"{label}, подтверждено {count} из {len(events)} хуков. {fix}",
                         f"{label}, {count} of {len(events)} hooks trusted. {fix}"), CODEX_FIX if missing else []
    return "ok", tr(f"{label}, подтверждено {count} из {len(events)} хуков",
                    f"{label}, {count} of {len(events)} hooks trusted")


def check_codex_modes(hooks):
    import main_menu
    rows = []
    for name in codex_harness.HOOK_COMMANDS:
        mode = name.removesuffix("-hook")
        if main_menu.mode_on(mode):
            rows.append(check_codex_hooks(hooks, name))
        else:
            rows.append(("off", tr(f"Codex {mode} выключен", f"Codex {mode} is off")))
    return rows


def check_codex():
    codex = codex_harness.executable()
    if not codex:
        return [("ok", tr("Codex отсутствует в PATH, проверка пропущена", "Codex isn't in PATH, check skipped"))]
    code, out = run([codex, "--version"], timeout=5)
    if code != 0 or not out.strip():
        return [("bad", tr("Codex не ответил на --version", "Codex didn't answer --version"))]
    rows = [("ok", "Codex " + out.splitlines()[0].strip().removeprefix("codex-cli "))]
    cwd = os.getcwd()
    try:
        with codex_harness.app_server(codex, cwd, experimental=True) as request:
            config = request("config/read", {"cwd": cwd})["config"]
            rows.append(check_codex_mcp(config))
            try:
                hooks = request("hooks/list", {"cwds": [cwd]})["data"][0]["hooks"]
            except (OSError, ValueError, KeyError, IndexError):
                hooks = None
            rows.extend(check_codex_modes(hooks))
            skills = request("skills/list", {"cwds": [cwd]})["data"]
    except (OSError, ValueError, KeyError, TypeError):
        return rows + [("bad", tr("Codex App Server не вернул данные установки.",
                                  "Codex App Server didn't return the install data."))]
    rows.append(("ok", tr("Codex видит навык $agentmeister", "Codex sees the $agentmeister skill")) if any(
        skill.get("name") == "agentmeister" and skill.get("enabled")
        for group in skills for skill in group["skills"]
    ) else ("warn", tr(f"Codex не видит навык $agentmeister. Запусти {CODEX_SETUP}",
                       f"Codex doesn't see the $agentmeister skill. Run {CODEX_SETUP}"), CODEX_FIX))
    footer = (config.get("tui") or {}).get("status_line")
    rows.append(("ok", tr(f"Строка состояния Codex, полей {len(footer)}", f"Codex status line, {len(footer)} fields"))
                if footer else
                ("warn", tr("Строка состояния Codex выключена. Поля можно выбрать через /statusline.",
                            "Codex status line is off. Pick its fields with /statusline.")))
    return rows


AGY_SETUP = "agentmeister --harness agy setup"


def mcp_fix(entry, args, fix):
    """Чужой сервер с нашим именем setup не трогает, поэтому исправления у него нет."""
    return [] if isinstance(entry, dict) and entry.get("args") != args else fix


def check_agy():
    """Antigravity CLI: версия, вход, хуки включенных режимов, MCP и строка состояния, как у Codex."""
    import agy_harness
    import main_menu
    from agy_hook import HOOKS
    agy = agy_harness.executable()
    if not agy:
        return [("ok", tr("Antigravity CLI отсутствует в PATH, проверка пропущена",
                          "Antigravity CLI isn't in PATH, check skipped"))]
    code, out = run([agy, "--version"], timeout=10)
    if code != 0 or not out.strip():
        return [("bad", tr("Antigravity CLI не ответил на --version", "Antigravity CLI didn't answer --version"))]
    rows = [("ok", "Antigravity CLI " + out.splitlines()[0].strip())]
    # токен agy в связке ключей: проверяем только, что запись есть, секрет не читаем
    signed = run(["/usr/bin/security", "find-generic-password", "-s", "gemini", "-a", "antigravity"], timeout=5)[0] == 0
    rows.append(("ok", tr("Вход в Antigravity выполнен", "Signed in to Antigravity")) if signed or os.environ.get("GEMINI_API_KEY")
                else ("warn", tr("В Antigravity не выполнен вход: запусти agy и войди в нем",
                                 "Not signed in to Antigravity: run agy and sign in there")))
    try:
        hooks = agy_harness.read_json(agy_harness.HOOKS_FILE)
    except (OSError, ValueError):
        hooks = {}
    for name in HOOKS:
        mode = name.removesuffix("-hook")
        if not main_menu.mode_on(mode):
            rows.append(("off", tr(f"Antigravity {mode} выключен", f"Antigravity {mode} is off")))
        elif hooks.get(agy_harness.hook_name(name)) == agy_harness.hook_spec(name):
            rows.append(("ok", tr(f"Antigravity {mode}, хук стоит", f"Antigravity {mode}, hook installed")))
        else:
            rows.append(("bad", tr(f"Antigravity {mode}: хука нет в {tilde(agy_harness.HOOKS_FILE)}. Запусти {AGY_SETUP}",
                                   f"Antigravity {mode}: no hook in {tilde(agy_harness.HOOKS_FILE)}. Run {AGY_SETUP}"),
                         AGY_FIX))
    try:
        servers = agy_harness.read_json(agy_harness.MCP_FILE).get("mcpServers") or {}
    except (OSError, ValueError):
        servers = {}
    if servers.get(agy_harness.MCP) != agy_harness.mcp_entry():
        rows.append(("warn", tr(f"MCP agentmeister в Antigravity не подключен. Запусти {AGY_SETUP}",
                                f"The agentmeister MCP isn't connected in Antigravity. Run {AGY_SETUP}"),
                     mcp_fix(servers.get(agy_harness.MCP), agy_harness.MCP_ARGS, AGY_FIX)))
    else:
        req = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}) + "\n"
        code, out = run([CM, *agy_harness.MCP_ARGS], timeout=5, stdin=req)
        try:
            tools = json.loads(out.splitlines()[0])["result"]["tools"]
            ok = code == 0 and isinstance(tools, list) and tools
        except (IndexError, ValueError, KeyError, TypeError):
            ok = False
        rows.append(("ok", tr(f"MCP agentmeister в Antigravity отвечает, инструментов {len(tools)}",
                              f"The agentmeister MCP in Antigravity responds, {len(tools)} tools")) if ok
                    else ("bad", tr("MCP agentmeister в Antigravity не ответил на tools/list.",
                                    "The agentmeister MCP in Antigravity didn't answer tools/list.")))
    try:
        line = agy_harness.read_json(agy_harness.SETTINGS_FILE).get("statusLine")
    except (OSError, ValueError):
        line = None
    if line == agy_harness.statusline_entry():
        rows.append(("ok", tr("Строка состояния Antigravity: promptsill", "Antigravity status line: promptsill")))
    elif isinstance(line, dict) and line.get("command"):
        rows.append(("ok", tr("У Antigravity своя строка состояния", "Antigravity has its own status line")))
    elif promptsill_path():
        rows.append(("warn", tr(f"Строка состояния Antigravity не настроена. Запусти {AGY_SETUP}",
                                f"The Antigravity status line isn't set up. Run {AGY_SETUP}"), AGY_FIX))
    else:
        rows.append(("warn", tr(f"Строки состояния Antigravity нет, ее рисует promptsill: {PROMPTSILL_HINT}, потом {AGY_SETUP}",
                                f"No Antigravity status line, promptsill draws it: {PROMPTSILL_HINT}, then {AGY_SETUP}")))
    return rows


ORI_SETUP = "agentmeister --harness ori setup"
# вторая строка обертки, которую пишет ori alias вместо claude, codex и других агентов
ORI_ALIAS_MARK = b"# managed by ori alias"


def ori_alias_of(name):
    """Путь к обертке ori alias, если команда name в PATH это она, иначе None."""
    import shutil
    path = shutil.which(name)
    if not path:
        return None
    try:
        with open(path, "rb") as f:
            head = f.read(4096)
    except OSError:
        return None
    return path if head.startswith(b"#!") and ORI_ALIAS_MARK in head else None


def check_ori():
    """Ori Code: версия, вход в OpenRouter, MCP agentmeister и подмена агентов через ori alias."""
    import agent_update
    import app_state
    import ori_harness
    rows = []
    # ori alias подменяет claude и codex и без самого Ori в PATH: тогда обычные вкладки идут через OpenRouter
    for name in ("claude", "codex", "agy"):
        alias = ori_alias_of(name)
        if alias:
            rows.append(("bad", tr(f"{name} в PATH это обертка ori alias ({tilde(alias)}): вкладки {name} идут через "
                                   f"OpenRouter, а не по подписке. Убери ее: ori unalias",
                                   f"{name} on PATH is an ori alias wrapper ({tilde(alias)}): {name} tabs go through "
                                   f"OpenRouter, not your subscription. Remove it: ori unalias")))
    ori = ori_harness.executable()
    if not ori:
        return rows + [("ok", tr("ori отсутствует в PATH, проверка Ori Code пропущена",
                                 "ori isn't in PATH, Ori Code check skipped"))]
    version = agent_update.version(ori, "ori")
    if not version:
        return rows + [("bad", tr("ori не ответил на version --semver", "ori didn't answer version --semver"))]
    rows.append(("ok", "Ori " + version))
    rows.append(("ok", tr("Вход в OpenRouter выполнен", "Signed in to OpenRouter")) if app_state.signed_in("ori")["signedIn"]
                else ("warn", tr("В OpenRouter не выполнен вход: ori login или Настройки → Агенты → Ori Code → Войти",
                                 "Not signed in to OpenRouter: ori login or Settings → Agents → Ori Code → Sign in")))
    try:
        servers = ori_harness.read_json(ori_harness.MCP_FILE).get("mcpServers") or {}
    except (OSError, ValueError):
        servers = {}
    if servers.get(ori_harness.MCP) != {"command": CM, "args": ori_harness.MCP_ARGS}:
        rows.append(("warn", tr(f"MCP agentmeister в Ori Code не подключен. Запусти {ORI_SETUP}",
                                f"The agentmeister MCP isn't connected in Ori Code. Run {ORI_SETUP}"),
                     mcp_fix(servers.get(ori_harness.MCP), ori_harness.MCP_ARGS, ORI_FIX)))
    else:
        req = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}) + "\n"
        code, out = run([CM, *ori_harness.MCP_ARGS], timeout=5, stdin=req)
        try:
            tools = json.loads(out.splitlines()[0])["result"]["tools"]
            ok = code == 0 and isinstance(tools, list) and tools
        except (IndexError, ValueError, KeyError, TypeError):
            ok = False
        rows.append(("ok", tr(f"MCP agentmeister в Ori Code отвечает, инструментов {len(tools)}",
                              f"The agentmeister MCP in Ori Code responds, {len(tools)} tools")) if ok
                    else ("bad", tr("MCP agentmeister в Ori Code не ответил на tools/list.",
                                    "The agentmeister MCP in Ori Code didn't answer tools/list.")))
    return rows


def check_notify():
    import notify
    if not notify.enabled():
        return [("ok", tr("уведомления выключены (agentmeister notify on)", "notifications off (agentmeister notify on)"))]
    if os.path.isdir(notify.AGENT.app):
        return [("ok", tr(f"уведомления: {tilde(notify.AGENT.app)}", f"notifications: {tilde(notify.AGENT.app)}"))]
    return [("bad", tr("уведомления включены, но приложения нет: agentmeister setup --steps notify-app соберет его (нужен swiftc)",
                       "notifications are on, but the app is missing: agentmeister setup --steps notify-app builds it (needs swiftc)"),
             setup_fix("notify-app"))]


def check_proxy():
    import proxy
    if proxy.configured():
        return [("ok", tr("прокси настроен (проверить выход: agentmeister proxy test)",
                          "proxy configured (test the exit: agentmeister proxy test)"))]
    return [("ok", tr("прокси не настроен, agentmeister -x недоступен", "proxy not configured, agentmeister -x is unavailable"))]


def check_shield():
    import proxy_shield
    info = proxy_shield.status()
    # выключенный щит не проблема, строки о нем нет
    if not info["on"]:
        return []
    return [("ok", proxy_shield.describe(info)) if info["ok"] else
            ("warn", proxy_shield.describe(info), ["proxy", "shield", "on", "--gui"])]


def check_browser():
    import browser_check
    out = []
    for _, record, now in browser_check.rows():
        level, text = browser_check.describe(record)
        if record.get("version") != now:
            level, text = "off", tr(f"профиль браузера: {record.get('name')} обновился до {now}, ключи проверятся при "
                                    "следующем открытии профиля",
                                    f"browser profile: {record.get('name')} was updated to {now}, its switches will be "
                                    "checked the next time the profile opens")
        out.append((level, text) if level == "ok" else (level, text, ["browser-check"]))
    return out


def check_lid():
    import claude_lid
    if not claude_lid.switched_on():
        return [("ok", tr("крышка: выключено, закрытая крышка усыпит Mac (agentmeister lid on)",
                          "lid: off, closing the lid puts the Mac to sleep (agentmeister lid on)"))]
    ready = claude_lid.ready()
    # из proxy-сессии сторожа не проверить: ps там запрещен, и без pid-файла он выглядел бы пропавшим
    if ready is None:
        return [("ok", tr("крышка: из proxy-сессии sudo не запустить, проверь в обычном терминале (agentmeister doctor)",
                          "lid: sudo can't run from a proxy session, check in a regular terminal (agentmeister doctor)"))]
    if claude_lid.disabled() and not claude_lid.watcher_pid():
        if ready:
            return [("warn", tr("сон отключен (pmset disablesleep 1), а сторожа нет: agentmeister lid release",
                                "sleep is disabled (pmset disablesleep 1) with no watcher: agentmeister lid release"),
                     ["lid", "release"])]
        # без правила sudoers release сон не вернет
        return [("warn", tr("сон отключен (pmset disablesleep 1), а сторожа нет: sudo pmset -a disablesleep 0",
                            "sleep is disabled (pmset disablesleep 1) with no watcher: sudo pmset -a disablesleep 0"))]
    if ready:
        return [("ok", tr(f"крышка: caffeinate-сессии не уснут и с закрытой крышкой (на батарее до "
                          f"{claude_lid.low_battery()}% заряда)",
                          f"lid: caffeinate sessions stay awake with the lid closed (on battery down to "
                          f"{claude_lid.low_battery()}%)"))]
    return [("warn" if read_config().get("lid") == "on" else "ok", tr("крышка: закрытая крышка усыпит Mac и в caffeinate-сессии (agentmeister lid setup)",
                      "lid: closing the lid puts the Mac to sleep even in caffeinate sessions (agentmeister lid setup)"),
             ["lid", "setup", "--gui"])]


def check_skills():
    """Скиллы Claude Code и Codex: подробности в agentmeister skills. Не беда, если скилл есть только у одного."""
    import skills_check
    skills = skills_check.report()["skills"]
    if not skills:
        return []
    kinds = {"broken": tr("ссылка никуда не ведет", "broken link"), "differs": tr("разошлись у Claude Code и Codex", "differ between Claude Code and Codex")}
    rows = []
    for state, text in kinds.items():
        names = [s["name"] for s in skills if s["state"] == state]
        if names:
            rows.append(("warn", tr("скиллы, ", "skills, ") + f"{text}: {', '.join(names[:5])}" + ("…" if len(names) > 5 else "") + " (agentmeister skills)"))
    names = [s["name"] for s in skills if s["state"] != "broken" and s["problems"]]
    if names:
        rows.append(("warn", tr("скиллы с ошибками: ", "skills with mistakes: ") + ", ".join(names[:5]) + ("…" if len(names) > 5 else "") + " (agentmeister skills)"))
    return rows or [("ok", tr(f"скиллы: {len(skills)}, копии не разошлись, ссылки целы", f"skills: {len(skills)}, no diverged copies or broken links"))]


def check_modes():
    import main_menu
    import translate
    states = {name: main_menu.mode_on(name) for name in ("humanize", "translate", "guard", "notify", "buildlog", "lid")}
    summary = ", ".join(f"{name} {tr('вкл', 'on') if on else tr('выкл', 'off')}" for name, on in states.items())
    rows = [("ok", tr("режимы: ", "modes: ") + summary)]
    if states.get("translate") and not (translate.key_source() or translate.fallback()):
        rows.append(("bad", tr("Для translate нужен ключ провайдера. Добавь его в настройках перевода.",
                               "Translate needs a provider key. Add one in translation settings.")))
    return rows



CHECKS = [check_install, check_commands, check_settings, check_iterm, check_mcp, check_codex, check_agy, check_ori, check_zsh,
          check_notify, check_proxy, check_shield, check_browser,
          check_lid, check_modes, check_skills]


def main(args):
    if any(a in ("-h", "--help", "help") for a in args):
        print(tr(USAGE, USAGE_EN))
        return 0
    marks = {"ok": OK, "off": "-", "warn": WARN, "bad": BAD}
    worst = "ok"
    for check in CHECKS:
        try:
            rows = check()
        except Exception as e:
            name = check.__name__[6:]
            rows = [("bad", tr(f"{name}: проверка упала ({e!r})", f"{name}: the check crashed ({e!r})"))]
        for level, text, _ in map(fields, rows):
            print(f"{marks[level]} {text}")
            if level == "bad" or (level == "warn" and worst == "ok"):
                worst = level
    print()
    print({"ok": tr("Все в порядке.", "All good."), "warn": tr("Работает, но есть что поправить.", "Works, but some things need fixing."),
           "bad": tr("Есть ошибки установки. Подробности выше.", "The install has errors. Details above.")}[worst])
    return 1 if worst == "bad" else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

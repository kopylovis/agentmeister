"""Antigravity CLI (agy) в agentmeister: запуск в папке проекта, установка и setup.

agentmeister --harness agy [проект] [-x [подписка] | -d] [-- флаги agy]   запустить agy
agentmeister --harness agy install                                        поставить Antigravity CLI из Homebrew
agentmeister --harness agy setup [--remove]                               хуки, MCP и строка состояния
agentmeister --harness agy mcp | statusline                               то, что вызывает сам agy
"""

import argparse
import json
import os
import shutil
import subprocess
import sys

from agy_hook import HOOKS, TOOL_MATCHER
from harness_launch import exec_session, launch_args, project_directory
from mnrhlib import CM, HOME, hook_command, is_hook, promptsill_path, tr, write_json

GEMINI = os.environ.get("AGENTMEISTER_GEMINI_DIR") or os.path.join(HOME, ".gemini")
# общие для CLI и приложения Antigravity файлы: хуки и MCP; настройки самого CLI отдельно
HOOKS_FILE = os.path.join(GEMINI, "config", "hooks.json")
MCP_FILE = os.path.join(GEMINI, "config", "mcp_config.json")
SETTINGS_FILE = os.path.join(GEMINI, "antigravity-cli", "settings.json")
MCP = "agentmeister"
MCP_ARGS = ["--harness", "agy", "mcp"]
# хуки agy синхронные и держат ход: столько ждем каждый
TIMEOUTS = {"humanize-hook": 10, "translate-hook": 20, "guard-hook": 10, "notify-hook": 30}


def executable():
    return shutil.which("agy")


def hook_name(name):
    """Имя хука в hooks.json agy: agentmeister-humanize и т. п."""
    return "agentmeister-" + name.removesuffix("-hook")


def read_json(path):
    try:
        with open(path, encoding="utf-8-sig") as f:
            text = f.read()
    except FileNotFoundError:
        return {}
    if not text.strip():
        return {}
    data = json.loads(text)
    if not isinstance(data, dict):
        raise ValueError(f"{path}: ожидался объект JSON")
    return data


def save_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    write_json(path, data, mode=0o600, newline=True, indent=2, ensure_ascii=False)


def hook_spec(name):
    handler = {"type": "command", "command": hook_command(f"agy-hook {name}"), "timeout": TIMEOUTS[name]}
    spec = {}
    for event in HOOKS[name]:
        # у PreToolUse и PostToolUse обработчики в группе с matcher, у остальных событий список обработчиков
        spec[event] = [{"matcher": TOOL_MATCHER, "hooks": [handler]}] if event in ("PreToolUse", "PostToolUse") \
            else [handler]
    return spec


def ours(spec):
    """Хук в hooks.json, который ставил agentmeister: все его команды agentmeister agy-hook."""
    commands = []
    for value in spec.values() if isinstance(spec, dict) else []:
        for item in value if isinstance(value, list) else []:
            if isinstance(item, dict) and isinstance(item.get("hooks"), list):
                commands += [h.get("command", "") for h in item["hooks"] if isinstance(h, dict)]
            elif isinstance(item, dict):
                commands.append(item.get("command", ""))
    return bool(commands) and all(is_hook(c, "agy-hook") for c in commands)


def configure_hooks(remove):
    data = read_json(HOOKS_FILE)
    changed = False
    for name in HOOKS:
        key = hook_name(name)
        current = data.get(key)
        if current is not None and not ours(current):
            print(tr(f"В {HOOKS_FILE} уже есть чужой хук {key}, оставил его.",
                     f"{HOOKS_FILE} already has a foreign hook {key}, kept it."), file=sys.stderr)
            continue
        if remove:
            if current is not None:
                del data[key]
                changed = True
        elif current != hook_spec(name):
            data[key] = hook_spec(name)
            changed = True
    if changed:
        save_json(HOOKS_FILE, data)
    return changed


def mcp_entry():
    return {"command": CM, "args": MCP_ARGS}


def configure_mcp(remove):
    data = read_json(MCP_FILE)
    servers = data.get("mcpServers")
    if servers is None:
        servers = data["mcpServers"] = {}
    if not isinstance(servers, dict):
        raise ValueError(f"{MCP_FILE}: mcpServers должен быть объектом")
    current = servers.get(MCP)
    mine = isinstance(current, dict) and current.get("args") == MCP_ARGS
    if current is not None and not mine:
        print(tr(f"В {MCP_FILE} уже есть чужой сервер {MCP}, оставил его.",
                 f"{MCP_FILE} already has a foreign server {MCP}, kept it."), file=sys.stderr)
        return False
    if remove:
        if current is None:
            return False
        del servers[MCP]
    elif current == mcp_entry():
        return False
    else:
        servers[MCP] = mcp_entry()
    save_json(MCP_FILE, data)
    return True


def statusline_entry():
    return {"type": "command", "command": hook_command("--harness agy statusline")}


def configure_statusline(remove):
    """Строка состояния agy через promptsill. Чужую строку состояния не трогаем."""
    data = read_json(SETTINGS_FILE)
    current = data.get("statusLine")
    mine = isinstance(current, dict) and "--harness agy statusline" in str(current.get("command", ""))
    if remove:
        if not mine:
            return False
        del data["statusLine"]
    else:
        if current is not None and not mine:
            print(tr("У agy уже своя строка состояния (statusLine), оставил ее.",
                     "agy already has its own status line (statusLine), kept it."))
            return False
        if not promptsill_path():
            print(tr("Строку состояния agy рисует promptsill: brew install kopylovis/tap/promptsill.",
                     "promptsill draws the agy status line: brew install kopylovis/tap/promptsill."))
            return False
        if current == statusline_entry():
            return False
        data["statusLine"] = statusline_entry()
    save_json(SETTINGS_FILE, data)
    return True


def setup(argv):
    parser = argparse.ArgumentParser(prog="agentmeister --harness agy setup",
                                     description=tr("Хуки agentmeister, MCP и строка состояния в Antigravity CLI (экспериментально).",
                                                    "agentmeister hooks, MCP and the status line in Antigravity CLI (experimental)."))
    parser.add_argument("--remove", action="store_true")
    remove = parser.parse_args(argv).remove
    configure_hooks(remove)
    configure_mcp(remove)
    configure_statusline(remove)
    if remove:
        print(tr("Хуки, MCP и строка состояния agentmeister убраны из agy.",
                 "agentmeister hooks, MCP and the status line are removed from agy."))
    else:
        print(tr("В agy стоят хуки humanize, translate, guard и notify, MCP agentmeister и строка состояния. "
                 "Новые сессии agy подхватят их сами.",
                 "agy has the humanize, translate, guard and notify hooks, the agentmeister MCP and the status line. "
                 "New agy sessions pick them up."))
    return 0


def install(argv):
    argparse.ArgumentParser(prog="agentmeister --harness agy install",
                            description=tr("Установить Antigravity CLI через Homebrew.",
                                           "Install Antigravity CLI with Homebrew.")).parse_args(argv)
    agy = executable()
    if not agy:
        brew = shutil.which("brew")
        if not brew:
            print(tr("Для установки agy нужен Homebrew. Команда brew не найдена в PATH.",
                     "Installing agy requires Homebrew. The brew command is missing from PATH."), file=sys.stderr)
            return 1
        print(tr("Homebrew ставит Antigravity CLI...", "Homebrew is installing Antigravity CLI..."), flush=True)
        result = subprocess.run([brew, "install", "--cask", "antigravity-cli"])
        if result.returncode:
            return result.returncode
        agy = executable()
        if not agy:
            print(tr("После установки команда agy не найдена в PATH.",
                     "agy was installed but the agy command is missing from PATH."), file=sys.stderr)
            return 1
    return subprocess.run([agy, "--version"]).returncode


def main(argv):
    if argv[:1] == ["install"]:
        return install(argv[1:])
    if argv[:1] == ["setup"]:
        try:
            return setup(argv[1:])
        except (OSError, ValueError) as error:
            print(error, file=sys.stderr)
            return 1
    if argv == ["mcp"]:
        # у agy те же инструменты, что у Codex: без перезапуска и /slim, которые умеет только Claude Code
        os.environ["MNRH_MCP_HARNESS"] = "agy"
        from mcp_server import mcp
        mcp()
        return 0
    if argv[:1] == ["statusline"]:
        path = promptsill_path()
        if path:
            os.execv(path, [path] + argv[1:])
        return 0
    try:
        args, forwarded = launch_args(argv, harness="agy",
                                     description=tr("Запуск Antigravity CLI в папке проекта (экспериментально).",
                                                    "Launch Antigravity CLI in a project folder (experimental)."))
        agy = executable()
        if not agy:
            print(tr("Команда agy не найдена. Установи Antigravity CLI: agentmeister --harness agy install.",
                     "The agy command is missing. Install Antigravity CLI: agentmeister --harness agy install."),
                  file=sys.stderr)
            return 1
        cwd = project_directory(args.project) if args.project else os.getcwd()
        exec_session([agy, *forwarded], cwd, args.mode, args.net or "direct", sandbox=False)
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

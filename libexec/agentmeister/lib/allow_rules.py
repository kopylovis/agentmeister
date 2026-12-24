"""Третий ответ на запрос разрешения: "да, и больше не спрашивать".

Правила берутся только из того, что предложил сам Claude Code (permission_suggestions хука PermissionRequest), и только
те, что разрешают: смена режима, папки, запреты и чужие настройки сюда не проходят. Правило показывают до нажатия
целиком, поэтому годится лишь такое, которое можно показать как есть. Правило, после которого агент без вопроса делал
бы почти что угодно, не предлагаем.
"""
import os
import re

from mnrhlib import HOME

SESSION, PROJECT = "session", "localSettings"
# столько правил и такой длины (в байтах) помещается в список "Ждут". Те же пределы в приложении: RemoteApproval.Offer
RULES_MAX, RULE_MAX = 5, 300
# скобок в имени нет, поэтому запись Bash(…) читается однозначно
TOOL_RE = re.compile(r"^[A-Za-z][\w.-]{0,199}$", re.ASCII)
SHELL_TOOLS = ("Bash", "PowerShell", "Monitor")
# запускают то, что им передали: Bash(python3 *) разрешает любой код
RUNNERS = {"bash", "sh", "zsh", "dash", "ksh", "fish", "pwsh", "env", "eval", "exec", "command", "builtin", "source", ".", "xargs",
           "nohup", "nice", "time", "timeout", "stdbuf", "watch", "caffeinate", "script", "arch", "xcrun", "python", "node", "deno",
           "bun", "bunx", "npx", "pnpx", "uvx", "tsx", "ts-node", "ruby", "perl", "php", "lua", "osascript", "swift"}
# что они сделают, решает подкоманда: git * и npm * слишком широки, а docker exec и uv run сами запускают чужую команду
BOXES = {"git", "gh", "npm", "pnpm", "yarn", "bundle", "uv", "poetry", "pipx", "mise", "direnv", "devbox", "docker", "podman",
         "kubectl", "go"}
BOX_RUN = {"run", "exec", "x", "dlx"}
# от root, на чужом компьютере и для удаления со звездочкой слишком широко любое
FAR = {"sudo", "doas", "su", "ssh", "rm"}
EDIT_TOOLS = ("Edit", "Write", "MultiEdit", "NotebookEdit")
# тут настройки и хуки самого агента: правка без вопроса дала бы ему любые права
OWN_RE = re.compile(r"(?:^|/)\.(?:claude|codex|git)(?:/|$)", re.IGNORECASE)
# дальше идет сам код: bash -lc, python3 -c, node -e
CODE_RE = re.compile(r"-[a-z]*[ce]$|--(?:eval|command)\b")


def text(rule):
    """Правило так, как его пишут в settings.json: Bash(swift build *)."""
    return f"{rule['toolName']}({rule['ruleContent']})" if "ruleContent" in rule else rule["toolName"]


def program(word):
    """Имя программы без пути, кавычек и номера версии. Диск Mac не различает регистр: Python3.12 это тоже python."""
    return re.sub(r"(?<=[a-z])[\d.]+$", "", os.path.basename(word.strip("'\"\\")).lower())


def broad_command(content):
    star = content.find("*")
    if star < 0:
        return False  # ровно эта команда
    words = content[:star].rstrip(":").split()
    # "swi*" подходит и под чужие команды, а имя целиком кончается пробелом или двоеточием
    if len(words) == 1 and not content[:star].endswith((" ", ":")):
        return True
    runner, before = False, ""
    for w in words:
        if runner and CODE_RE.match(w):
            return True
        # флаги, числа и переменные еще не говорят, что именно запустят
        if w[0] in "-0123456789" or "=" in w:
            continue
        name = program(w)
        if name in FAR or w[0] in "$`":
            return True
        if name in RUNNERS:
            runner = True
        elif name not in BOXES and not (before in BOXES and name in BOX_RUN):
            return False
        before = name
    return True


def broad_path(content):
    """Весь диск, весь проект, вся домашняя папка или то, что выше нее. // в правиле это путь от корня диска."""
    base = content.split("*", 1)[0]
    if not base.strip("/.~"):
        return True
    if "*" not in content or not base.startswith(("//", "~/")):
        return False
    base = os.path.normpath("/" + base.lstrip("/") if base[0] == "/" else HOME + base[1:])
    return (HOME + "/").lower().startswith(base.lower().rstrip("/") + "/")


def broad(tool, name, content):
    """tool: инструмент, о котором спросили."""
    if content is None:
        # весь инструмент: только этот самый инструмент MCP, он делает одно дело, и поиск в сети
        return name != tool or not (name == "WebSearch" or name.startswith("mcp__"))
    # у инструмента MCP правило со скобками ни под что не подходит
    if name.startswith("mcp__") or not content.removeprefix("domain:").strip(" *:"):
        return True
    if name in EDIT_TOOLS and OWN_RE.search(content):
        return True
    return broad_command(content) if name in SHELL_TOOLS else broad_path(content)


def clean(tool, rule, plain):
    """Правило из предложения с одними нужными полями или None, если его нельзя показать и предложить."""
    name, content = (rule.get("toolName"), rule.get("ruleContent")) if isinstance(rule, dict) else (None, None)
    if not isinstance(name, str) or not TOOL_RE.match(name) or not isinstance(content, (str, type(None))):
        return None
    content = content or None
    if broad(tool, name, content):
        return None
    out = {"toolName": name, "ruleContent": content} if content else {"toolName": name}
    shown = text(out)
    # невидимые знаки и переносы строк показали бы не то правило
    return out if shown.isprintable() and len(shown.encode("utf-8", "replace")) <= RULE_MAX and plain(shown) else None


def managed_only():
    """Организация принимает только свои правила: свое Claude Code записал бы зря, он и сам его тогда не предлагает."""
    import claude_settings
    try:
        return claude_settings.load(claude_settings.MANAGED).get("allowManagedPermissionRulesOnly") is True
    except (OSError, ValueError):
        return True


def offer(tool, suggestions, plain=lambda shown: True):
    """{'rules': [...], 'destinations': [...]} или None. Предложенное берется целиком или никак: если вместе с правилом
    нужны еще папка или другой режим, одно правило от вопроса не избавит. До конца сессии можно взять все, а в проект
    только то, что Claude Code сам туда предложил.
    plain(правило): можно ли показать его как есть (в нем не прячут пароль)."""
    rules, places = [], set()
    for s in suggestions if isinstance(suggestions, list) else []:
        if not isinstance(s, dict) or s.get("type") != "addRules" or s.get("behavior") != "allow" \
                or s.get("destination") not in (SESSION, PROJECT) or not isinstance(s.get("rules"), list):
            return None
        ready = [clean(tool, r, plain) for r in s["rules"][:RULES_MAX + 1]]
        if not ready or None in ready:
            return None
        places.add(s["destination"])
        rules += [r for i, r in enumerate(ready) if r not in rules and r not in ready[:i]]
    if not rules or len(rules) > RULES_MAX or managed_only():
        return None
    return {"rules": rules, "destinations": [SESSION] + ([PROJECT] if places == {PROJECT} else [])}


def update(rules, destination):
    """Запись для updatedPermissions в решении хука."""
    return {"type": "addRules", "rules": rules, "behavior": "allow", "destination": destination}

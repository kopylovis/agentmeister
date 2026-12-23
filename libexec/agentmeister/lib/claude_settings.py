"""~/.claude/settings.json: чтение, атомарная запись, хуки и statusLine agentmeister.

Хуки берутся из mnrhlib.HOOKS: (событие, команда agentmeister, async, matcher).
"""
import json
import os
import shlex
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CLAUDE_HOME, HOOK_TIMEOUTS, HOOKS, STATUS_CMD, hook_command, is_hook, tr  # noqa: E402

PATH = os.path.join(CLAUDE_HOME, "settings.json")
# Ключи, которые старые версии Claude Code держали в ~/.claude.json; новые его еще читают
LEGACY = os.path.join(os.path.expanduser("~"), ".claude.json")
MANAGED = "/Library/Application Support/ClaudeCode/managed-settings.json"


def load(path=PATH):
    """settings.json как dict; {} если файла нет. ValueError, если это не JSON-объект."""
    try:
        with open(path) as f:
            data = json.load(f)
    except FileNotFoundError:
        return {}
    if not isinstance(data, dict):
        raise ValueError(tr("ожидался JSON-объект", "expected a JSON object"))
    return data


def setting_files(cwd=None, user=PATH, legacy=LEGACY, managed=MANAGED):
    """Файлы настроек Claude Code по старшинству: managed, settings.local.json и settings.json проекта,
    пользовательский, потом ~/.claude.json от старых версий."""
    project = [os.path.join(cwd, ".claude", name) for name in ("settings.local.json", "settings.json")] if cwd else []
    return [managed, *project, user, legacy]


def setting(key, cwd=None, user=PATH, legacy=LEGACY, managed=MANAGED):
    """Значение ключа настроек Claude Code с учетом старшинства файлов. None, если нигде нет."""
    for path in setting_files(cwd, user, legacy, managed):
        try:
            data = load(path)
        except (OSError, ValueError):
            continue
        if key in data:
            return data[key]
    return None


def sandbox_setting(key, cwd=None):
    """Ключ из раздела sandbox настроек Claude Code (его собственная песочница). Claude Code складывает раздел из всех
    файлов по ключам, поэтому каждый ключ ищется отдельно. None, если нигде не задан."""
    for path in setting_files(cwd):
        try:
            sandbox = load(path).get("sandbox")
        except (OSError, ValueError):
            continue
        if isinstance(sandbox, dict) and key in sandbox:
            return sandbox[key]
    return None


class Changed(OSError):
    """settings.json поменяли, пока мы его правили."""


def file_state(path):
    try:
        st = os.stat(path)
    except FileNotFoundError:
        return None
    return st.st_ino, st.st_size, st.st_mtime_ns


def save_atomic(data, path=PATH, expect=False):
    """Записать через временный файл и os.replace. settings.json из dotfiles остается ссылкой.
    expect (file_state до чтения): если файл с тех пор поменялся, не записывать и бросить Changed."""
    path = os.path.realpath(path)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.mnrh-tmp"
    try:
        with open(tmp, "w") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
        if os.path.exists(path):
            os.chmod(tmp, os.stat(path).st_mode & 0o7777)
        if expect is not False and file_state(path) != expect:
            raise Changed(tr(f"{path} поменялся во время правки", f"{path} changed while being edited"))
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.remove(tmp)


def update(change, path=PATH, attempts=5):
    """Прочитать, поправить и записать settings.json, не затерев чужую правку: settings.json пишут и живые
    Claude Code, и другие команды agentmeister. change(data) правит data на месте и возвращает результат; если
    он ложный, файл не пишется. Файл поменялся между чтением и записью: читаем и правим заново, как
    claude_open.trust для ~/.claude.json. ValueError, если файл не JSON-объект."""
    real = os.path.realpath(path)
    for _ in range(attempts):
        before = file_state(real)
        data = load(path)
        result = change(data)
        if not result:
            return result
        try:
            save_atomic(data, path, expect=before)
            return result
        except Changed:
            time.sleep(0.05)
    raise OSError(tr(f"{path} все время меняется, попробуй еще раз", f"{path} keeps changing, try again"))


def hook_entries(settings):
    """[(событие, matcher, команда, async)] всех хуков в settings. ValueError, если hooks не в формате Claude Code."""
    hooks = settings.get("hooks") or {}
    out = []
    try:
        for event, entries in hooks.items():
            for e in entries:
                for h in e.get("hooks", []):
                    out.append((event, e.get("matcher"), str(h.get("command", "")), bool(h.get("async"))))
    except (AttributeError, TypeError) as e:
        raise ValueError(f"hooks: {e}") from None
    return out


def hook_commands(settings):
    """[(событие, matcher, команда)] всех хуков в settings. ValueError, если hooks не в формате Claude Code."""
    return [row[:3] for row in hook_entries(settings)]


def rows(cmd):
    """Строки HOOKS одной команды, например notify-hook."""
    return [r for r in HOOKS if r[1] == cmd]


def lost_program(command):
    """Путь программы хука, если он полный, а файла там больше нет: agentmeister переехал или его удалили."""
    try:
        words = shlex.split(command)
    except ValueError:
        return None
    return words[0] if words and os.path.isabs(words[0]) and not os.access(words[0], os.X_OK) else None


def missing(settings, wanted=HOOKS, exact=False):
    """Строки wanted, которых нет в settings. Хук, чьей программы больше нет, не считается. exact: matcher и async тоже
    должны совпасть, иначе хук считается старым (так PreToolUse buildlog-hook, бывший async, переставится синхронным:
    updatedInput от async не берется)."""
    have = [h for h in hook_entries(settings) if not lost_program(h[2])]
    return [r for r in wanted if not any(ev == r[0] and (not exact or (m == r[3] and a == bool(r[2])))
                                         and is_hook(c, r[1]) for ev, m, c, a in have)]


def entry(cmd, run_async, matcher):
    hook = {"type": "command", "command": hook_command(cmd), "timeout": HOOK_TIMEOUTS.get(cmd, 10)}
    if run_async:
        hook["async"] = True
    return dict({"matcher": matcher} if matcher else {}, hooks=[hook])


def without_hook(entries, cmd):
    """Записи события без наших хуков cmd. Чужие хуки в той же записи остаются, запись уходит, только если
    в ней не осталось ни одного хука."""
    out = []
    for e in entries:
        inner = e.get("hooks") if isinstance(e, dict) else None
        if not isinstance(inner, list):
            out.append(e)
            continue
        kept = [h for h in inner if not (isinstance(h, dict) and is_hook(str(h.get("command", "")), cmd))]
        if len(kept) == len(inner):
            out.append(e)
        elif kept:
            out.append(dict(e, hooks=kept))
    return out


def ensure_hooks(settings, install=True, wanted=HOOKS):
    """Переставить наши хуки: их (и старые mnrh claude ...) убрать, при install добавить в конец."""
    hooks = settings.setdefault("hooks", {})
    for event, cmd, run_async, matcher in wanted:
        entries = without_hook(hooks.get(event, []), cmd)
        if install:
            entries.append(entry(cmd, run_async, matcher))
        if entries:
            hooks[event] = entries
        else:
            hooks.pop(event, None)
    if not hooks:
        settings.pop("hooks")


def add_missing_hooks(settings, wanted):
    """Добавить хуки из wanted, которых нет; остальные записи не трогает. Возвращает события добавленных."""
    added = missing(settings, wanted)
    hooks = settings.setdefault("hooks", {})
    for event, cmd, run_async, matcher in added:
        # прежний хук той же команды мог остаться, если его программы больше нет
        hooks[event] = without_hook(hooks.get(event, []), cmd) + [entry(cmd, run_async, matcher)]
    return [r[0] for r in added]


# Claude Code удаляет переписки старше cleanupPeriodDays, по умолчанию через 30 дней. Поиск по сессиям
# и /resume теряют все старше месяца, поэтому setup просит хранить год. Свое значение пользователя не трогаем.
RETENTION_DAYS = 365


def ensure_retention(settings, install=True):
    """True, если записали cleanupPeriodDays (его не было). setup --remove убирает только наше значение."""
    if not install:
        if settings.get("cleanupPeriodDays") == RETENTION_DAYS:
            settings.pop("cleanupPeriodDays")
        return False
    if "cleanupPeriodDays" in settings:
        return False
    settings["cleanupPeriodDays"] = RETENTION_DAYS
    return True


def statusline_command(settings):
    line = settings.get("statusLine")
    return str(line.get("command", "")) if isinstance(line, dict) else ""


def ensure_statusline(settings, promptsill, install=True):
    """promptsill (путь или None) в statusLine, если там пусто или заглушка agentmeister statusline.
    Без promptsill заглушка mnrh claude переписывается на agentmeister. install=False убирает нашу строку.
    Чужую statusLine не трогает. Возвращает True, если что-то поменял."""
    line = settings.get("statusLine")
    command = statusline_command(settings)
    if install and promptsill and (not line or is_hook(command, STATUS_CMD)):
        settings["statusLine"] = {"type": "command", "command": shlex.quote(promptsill),
                                  "padding": 0, "refreshInterval": 10}
    elif install and is_hook(command, STATUS_CMD):
        settings["statusLine"] = dict(line, command=hook_command(STATUS_CMD))
    elif not install and (is_hook(command, STATUS_CMD) or "promptsill" in command):
        settings.pop("statusLine")
    else:
        return False
    return True

"""Что сессия из песочницы proxy может попросить запустить вне ее. Одно правило для всех путей:

- перезапуск вкладки (restart_job.confine): задание пишет сама сессия;
- восстановление после сбоя (claude_live.launch_plan): запись пишет хук внутри песочницы;
- host-run open (claude_open.host_open_command): просит сессия, выполняет исполнитель вне песочницы;
- запрос вкладки в приложении (Workspace.swift, openRequest, и OpenFlags.swift): копия на Swift, ее сверяют с теми же примерами.

Просьбе верим целиком, только если за нее есть расписка: ее кладут в папку состояния proxy, куда песочница писать не
может, или исполнитель видит, что клиент не в песочнице. Иначе новая сессия идет через proxy, строгость не слабее, чем
у вкладки по записи лаунчера (или строгая, если записи нет), а флаги, ослабляющие защиту, не проходят.

Примеры на каждый случай лежат в tests/fixtures/launch_policy.json. Модуль берет только stdlib, mnrhlib и claude_proc:
хук zsh ждет его перед приглашением."""
import os
import re
import shlex
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import UUID_RE, tr  # noqa: E402
from claude_proc import DROP, FLAG_VALUES  # noqa: E402

# имя подписки proxy, как SUB_NAME в proxy.py
SUB_NAME = re.compile(r"[a-z][a-z0-9-]{0,19}")
# режимы разрешений без обхода проверок: bypassPermissions включает только сам пользователь
PERMISSION_MODES = ("default", "acceptEdits", "auto", "plan")
EFFORTS = ("low", "medium", "high", "xhigh", "max")
MODEL_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._\[\]-]{0,63}")
# Флаги сессии при перезапуске задает само задание (--resume, --session-id), а имя (-n, --name) оставляем
SESSION_FLAGS = DROP - {"-n", "--name"}
# Флаги, которые защиту не ослабляют. Остальные (права, настройки и хуки, MCP, плагины, папки, системный промпт,
# инструменты) только с распиской или как у последней proxy-сессии вкладки
SAFE_FLAGS = {"--model", "--effort", "--fallback-model", "-n", "--name", "--autocompact", "--max-budget-usd",
              "-d", "--debug", "--verbose", "--brief", "--ax-screen-reader", "--no-chrome", "--prompt-suggestions",
              "--disallowedTools", "--disallowed-tools", "--strict-mcp-config", "--safe-mode", "--restricted",
              "--disable-slash-commands", "--exclude-dynamic-system-prompt-sections", "--forward-subagent-text",
              "--include-hook-events", "--include-partial-messages", "--remote-control"}
# значения этих флагов проверяются и у просьбы без расписки
CHECKED = {"--permission-mode": lambda v: v in PERMISSION_MODES,
           "--effort": lambda v: v in EFFORTS,
           "--model": lambda v: bool(MODEL_RE.fullmatch(v))}
# какой разговор открыть: только в просьбе о новой сессии, при перезапуске его задает задание
OPENING = {"--continue": lambda v: v is None, "-c": lambda v: v is None, "--fork-session": lambda v: v is None,
           "--resume": lambda v: v is not None and bool(UUID_RE.fullmatch(v)),
           "-r": lambda v: v is not None and bool(UUID_RE.fullmatch(v))}


class Refused(ValueError):
    """Просьбу выполнить нельзя."""


class Launch:
    """Решение: proxy (True по очереди, имя подписки или False), strict, flags и notes о том, что поменяли."""

    def __init__(self, proxy, strict, flags, notes=()):
        self.proxy, self.strict, self.flags, self.notes = proxy, bool(strict and proxy is not False), list(flags), list(notes)


def known_flag(name):
    return name in FLAG_VALUES and name not in SESSION_FLAGS


def split_flags(args, known=known_flag):
    """Флаги по одному с их значениями и то, что флагами не разобрать: ([("--model", "opus"), ("--verbose",)], [...]).
    Разбор тот же, что у claude: флаг с обязательным значением берет следующее слово, даже если оно начинается с "-"."""
    groups, rest, i = [], [], 0
    while i < len(args):
        a = args[i]
        i += 1
        name, eq, _ = a.partition("=")
        if a.startswith("-") and known(name):
            kind = "none" if eq else FLAG_VALUES[name]
            if eq and FLAG_VALUES[name] == "none":
                rest.append(a)
                continue
            take = 1 if kind == "one" else 0
            if kind in ("maybe", "many"):
                while i + take < len(args) and not args[i + take].startswith("-"):
                    take += 1
                    if kind == "maybe":
                        break
            if i + take > len(args):
                rest.append(a)
                continue
            groups.append((a, *args[i:i + take]))
            i += take
            continue
        rest.append(a)
        while i < len(args) and not args[i].startswith("-"):
            rest.append(args[i])
            i += 1
    return groups, rest


def value_of(group):
    name, eq, value = group[0].partition("=")
    return name, value if eq else group[1] if len(group) > 1 else None


def allowed(group, opening=False):
    """Можно ли этот флаг со значением просить из песочницы."""
    name, value = value_of(group)
    check = CHECKED.get(name) or (OPENING.get(name) if opening else None)
    if check:
        return check(value) if value is not None or name in OPENING else False
    return name in SAFE_FLAGS


def good_proxy(value):
    return value is True or value is False or isinstance(value, str) and bool(SUB_NAME.fullmatch(value))


def decide(request, record=None, vouched=False, *, opening=False, proxy_ready=True, inside=False):
    """request: {"proxy": True, False или подписка, "strict": bool, "flags": [...]}, что просят. У Codex (kind codex)
    строгости и флагов нет.
    record: запись лаунчера {"proxy", "strict", "flags"} о сессии, которая просит, None если ее не нашли. С "foreign"
    это только запись вкладки, а кто просит, неизвестно: из нее берется подписка, а строгость и флаги нет. С "kind"
    не claude это Codex, терминал или proxy run: "не строгая" про них не значит, что нестрогим был Claude.
    inside: выполнять просьбу будет сама песочница. Строгость там не поднять, она остается прежней.
    vouched: просьба точно не из песочницы. opening: просят новую сессию, а не ту же самую: лишний флаг тогда отказ, а
    не "не перенесен", и у прежней сессии его не взять. proxy_ready: настроен ли proxy. -> Launch или Refused."""
    proxy, strict = request.get("proxy", False), request.get("strict") is True
    if not good_proxy(proxy):
        proxy = True
    args = [a for a in request.get("flags") or [] if isinstance(a, str)]
    if opening:
        return Launch(*open_route(proxy, strict, record, vouched, proxy_ready), check_open_args(args, vouched))
    groups, _ = split_flags(args)
    if vouched:
        return Launch(proxy, strict, [a for g in groups for a in g])
    notes = []
    foreign = bool(record and record.get("foreign"))
    if foreign and proxy is not False:
        proxy = record["proxy"]
    if proxy is False:
        if not proxy_ready:
            raise Refused(tr("просьба могла прийти из песочницы, а proxy не настроен: открой сессию сам",
                             "the request may come from the sandbox and the proxy isn't set up: open the session yourself"))
        proxy = record["proxy"] if record else True
        notes.append(tr("сессия этой вкладки шла через proxy, перезапуск тоже через него",
                        "this tab's session went through the proxy, so the restart does too") if record else
                     tr("не видно, что сессия шла напрямую, перезапуск через proxy",
                        "nothing shows the session went directly, so the restart goes through the proxy"))
    if request.get("kind", "claude") != "claude":
        return Launch(proxy, False, [], notes)
    other = bool(record) and record.get("kind", "claude") != "claude"
    if not strict and not inside and (record is None or foreign or other or record["strict"]):
        strict = True
        notes.append(tr("строгий режим: записи о запуске этой вкладки нет", "strict mode: there's no launch record for this tab")
                     if record is None else
                     tr("строгий режим: не видно, что перезапуск просила сессия этой вкладки",
                        "strict mode: nothing shows that this tab's session asked for the restart") if foreign else
                     tr("строгий режим: в этой вкладке запускали не Claude Code",
                        "strict mode: this tab wasn't running Claude Code") if other else
                     tr("строгий режим сохранен", "strict mode is kept"))
    own = set(split_flags(record["flags"])[0]) if record and not foreign else set()
    kept, dropped = [], []
    for g in groups:
        (kept if allowed(g) or g in own else dropped).extend(g)
    if dropped:
        notes.append(tr(f"флаги не перенесены, с ними сессия не запускалась: {shlex.join(dropped)}",
                        f"flags not carried over, the session wasn't started with them: {shlex.join(dropped)}"))
    return Launch(proxy, strict, kept, notes)


def open_route(proxy, strict, record, vouched, proxy_ready):
    """Маршрут и строгость новой сессии. Сессии из песочницы строгость назначает тот, кто выполняет: клиент мог ее
    не назвать."""
    if vouched:
        return proxy, strict
    if proxy is False:
        raise Refused(tr("из сессии через proxy новая открывается только через proxy",
                         "a proxied session only opens proxied ones"))
    if not proxy_ready:
        raise Refused(tr("proxy не настроен", "the proxy isn't set up"))
    return proxy, strict or record is None or record["strict"]


def check_open_args(args, vouched=False):
    """Аргументы claude для новой сессии: разрешенные флаги и один первый запрос, после "--" или без него. Не из
    песочницы можно любые. Возвращает их как были, на первом лишнем Refused."""
    if vouched:
        return args
    cut = args.index("--") if "--" in args else len(args)
    head, prompts = args[:cut], args[cut + 1:]
    known = lambda name: name in FLAG_VALUES and (known_flag(name) or name in OPENING)  # noqa: E731
    groups, rest = split_flags(head, known)
    for g in groups:
        if not allowed(g, opening=True):
            raise Refused(tr(f"флаг claude {g[0]} из песочницы нельзя", f"claude flag {g[0]} isn't allowed from the sandbox"))
    for a in rest:
        if a.startswith("-") and a != "-":
            raise Refused(tr(f"флаг claude {a} не подходит", f"claude flag {a} isn't allowed"))
    if len(rest) + len(prompts) > 1:
        raise Refused(tr("первый запрос только один: возьми его в кавычки", "only one first prompt: put it in quotes"))
    return args

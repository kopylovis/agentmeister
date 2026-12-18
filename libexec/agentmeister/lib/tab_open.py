"""open_codex и open_terminal: Codex и терминал во вкладке Agentmeister.

Маршрут Codex выбрать нельзя, как и у open_claude: в приложении это маршрут Codex по умолчанию из настроек (с
настроенным proxy всегда через него), вне приложения Codex открывается в iTerm2 или Terminal как у этой сессии.
Терминал открывается только вкладкой приложения, и маршрут у него выбирают: route."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import HOME, LOCAL_CLI, tilde, tr  # noqa: E402
import claude_open  # noqa: E402
from claude_open import MODES, SUB_RE, find_target, launch, pick_placement, session_route, shell_line, via_app  # noqa: E402

# приложение закрывает вопрос о прямом терминале через две минуты (directTerminalConfirmWait), ответа ждем чуть дольше
CONFIRM_WAIT = 135.0

PLACEMENT = {"type": "string", "enum": ["tab", "window"],
             "description": "только для терминала: tab открывает вкладку в текущем окне iTerm2. По умолчанию в iTerm2 "
                            "открывается вкладка, в Terminal окно. Из вкладки Agentmeister всегда вкладка приложения."}

CODEX_TOOL = {
    "name": "open_codex",
    "description": (
        "Открыть новый Codex через agentmeister. Из вкладки десктопного Agentmeister он открывается новой вкладкой "
        "приложения, иначе вкладкой iTerm2 или окном Terminal. Маршрут выбрать нельзя: в Agentmeister это маршрут "
        "Codex по умолчанию из настроек, в терминале как у этой сессии. Вызови сначала без project: получишь список "
        "проектов и режимов, покажи его пользователю и спроси, что выбрать (если он уже назвал проект, можно сразу). "
        "Потом вызови с project и mode."),
    "inputSchema": {
        "type": "object",
        "properties": {
            "project": {"type": "string", "description": "проект: имя папки или его начало; «~» — домашний каталог"},
            "placement": PLACEMENT,
            "mode": {"type": "string", "enum": ["caffeinate", "normal"],
                     "description": "caffeinate — Mac не уснёт, пока идёт сессия; normal — обычная. По умолчанию как в agentmeister defaults"},
            "prompt": {"type": "string", "description": "первый запрос для нового Codex (необязательно)"},
        },
    },
}

TERMINAL_TOOL = {
    "name": "open_terminal",
    "description": (
        "Открыть терминал (shell входа) в папке проекта новой вкладкой десктопного Agentmeister. Работает только из "
        "вкладки приложения. Маршрут выбирают: route. Вызови сначала без project: "
        "получишь список проектов и маршрутов, покажи его пользователю и спроси, что выбрать (если он уже назвал "
        "проект и маршрут, можно сразу). Команду в терминале запустить нельзя, он открывается пустым. Терминал "
        "напрямую Agentmeister открывает только после подтверждения пользователя в окне приложения: если он "
        "отказал, не повторяй без его новой просьбы."),
    "inputSchema": {
        "type": "object",
        "properties": {
            "project": {"type": "string", "description": "проект: имя папки или его начало; «~» — домашний каталог"},
            "route": {"type": "string",
                      "description": "default (по умолчанию) — маршрут терминала из настроек Agentmeister; direct — "
                                     "напрямую, без песочницы, после подтверждения пользователя; proxy — через proxy "
                                     "по очереди по подпискам; имя подписки — только через нее"},
        },
    },
}


def codex_choices(root, dirs, note=""):
    return claude_open.choices(root, dirs, note, tool="open_codex")


def subscriptions():
    """Подписки proxy или пустой список, если proxy не настроен."""
    import proxy
    try:
        return proxy.sub_names() if proxy.configured() else []
    except Exception:
        return []


def terminal_choices(root, dirs, note=""):
    lines = [note] if note else []
    lines.append(tr(f"Проекты в {root} (ветка, последний коммит):", f"Projects in {root} (branch, last commit):"))
    lines.append(tr("  ~  домашний каталог", "  ~  home folder"))
    lines += [f"  {claude_open.project_label(d, dirs)}  ({claude_open.git_line(d)})" for d in dirs]
    lines.append("")
    subs = subscriptions()
    lines.append(tr("Маршрут: default — по умолчанию, из настроек терминала в Agentmeister; direct — напрямую, "
                    "с подтверждением пользователя в приложении",
                    "Route: default comes from the terminal settings in Agentmeister; direct goes directly after the "
                    "user confirms it in the app") +
                 (tr("; proxy — через proxy по очереди по подпискам", "; proxy goes through the proxy, subscriptions "
                     "in order") if subs else "") +
                 (tr(f"; или только через подписку: {', '.join(subs)}", f"; or only through a subscription: "
                     f"{', '.join(subs)}") if subs else "") + ".")
    lines.append(tr("Покажи список пользователю и спроси, какой проект и маршрут открыть, затем вызови open_terminal "
                    "с project и route.",
                    "Show the list to the user and ask which project and route to open, then call open_terminal "
                    "with project and route."))
    return "\n".join(lines)


def app_answer(answer, what, target, extra=""):
    """Ответ приложения на запрос вкладки -> (текст, ошибка ли)."""
    if not answer.get("ok"):
        error = answer.get("error") or tr("без причины", "no reason given")
        if error == "bad request":
            # старое приложение не знает codex и terminal: без path оно отказывает, а не открывает Claude
            error = tr("приложение не знает такой запрос, обнови Agentmeister", "the app doesn't know this request, "
                       "update Agentmeister")
        return tr(f"Agentmeister не открыл вкладку: {error}.", f"Agentmeister didn't open a tab: {error}."), True
    how = answer.get("route")
    how = (tr(", напрямую", ", directly") if how == "direct" else
           tr(f", через proxy {how[4:]}", f", through the proxy {how[4:]}") if isinstance(how, str) and how.startswith("vps:")
           else tr(", через proxy", ", through the proxy") if how == "vps" else "")
    return tr(f"Открыл в Agentmeister новую вкладку: {what} в {tilde(target)}{how}.{extra}",
              f"Opened a new tab in Agentmeister: {what} in {tilde(target)}{how}.{extra}"), False


def in_terminal(args, line, what, target):
    """Набрать line в новой вкладке iTerm2 или окне Terminal. -> (текст, ошибка ли)"""
    try:
        term, placement, note = pick_placement(args)
    except ValueError as e:
        return str(e), True
    if term == "iTerm.app" and "placement" not in args:
        placement = "auto"
    tty, err = launch(term, line, placement)
    app = "iTerm2" if term == "iTerm.app" else "Terminal"
    if not tty:
        # из песочницы proxy iTerm2 и Terminal не принимают Apple Events, а host-run open умеет только Claude
        return tr(f"Не удалось открыть {app} ({err}). Открой новую вкладку (⌘T) и выполни:\n{line}",
                  f"Couldn't open {app} ({err}). Open a new tab (⌘T) and run:\n{line}"), True
    return tr(f"Открыл {app} ({tty}): {what} в {tilde(target)}.{note}",
              f"Opened {app} ({tty}): {what} in {tilde(target)}.{note}"), False


def open_codex(args, cm):
    """-> (текст, ошибка ли)"""
    target, refusal = find_target(args, codex_choices)
    if refusal:
        return refusal
    import session_defaults
    mode = args.get("mode") or session_defaults.open_mode()
    if mode not in MODES:
        return tr(f"Режим бывает caffeinate или normal, а не «{mode}».",
                  f"Mode is caffeinate or normal, not \"{mode}\"."), True
    prompt = args.get("prompt") or ""
    # path вместо cwd старое приложение отклонило бы и открыло бы Claude, поэтому папка идет в cwd
    answer = via_app({"agent": "codex", "cwd": target, "name": "~" if target == HOME else os.path.basename(target),
                      "prompt": prompt, "awake": mode == "caffeinate"})
    if answer is not None:
        return app_answer(answer, "Codex", target, tr(" Первый запрос передан.", " The first prompt was sent.")
                          if prompt and answer.get("ok") else "")
    net, route = session_route()
    cmd = [LOCAL_CLI if net == "-x" else cm, "--harness", "codex", target, MODES[mode], *route, "--new"]
    # первое "--" отделяет аргументы codex, второе не дает запросу с дефиса стать флагом codex
    if prompt:
        cmd += ["--", "--", prompt]
    via = tr(", через proxy", ", through the proxy") if net == "-x" else ""
    return in_terminal(args, shell_line(cmd), tr(f"Codex, режим {mode}{via}", f"Codex, mode {mode}{via}"), target)


def terminal_route(route):
    """route из запроса -> ключ маршрута приложения: None (по умолчанию), direct, vps или vps:<подписка>."""
    route = (route or "default").strip()
    if route == "default":
        return None
    if route == "direct":
        return "direct"
    if route in ("proxy", "vps"):
        return "vps"
    name = route[4:] if route.startswith("vps:") else route
    if SUB_RE.fullmatch(name):
        return "vps:" + name
    raise ValueError(tr(f"route бывает default, direct, proxy или имя подписки, а не «{route}».",
                        f"route is default, direct, proxy or a subscription name, not \"{route}\"."))


def open_terminal(args, cm):
    """-> (текст, ошибка ли)"""
    target, refusal = find_target(args, terminal_choices)
    if refusal:
        return refusal
    try:
        route = terminal_route(args.get("route"))
    except ValueError as e:
        return str(e), True
    request = {"agent": "terminal", "cwd": target, "name": "~" if target == HOME else os.path.basename(target)}
    if route:
        request["route"] = route
    # терминал напрямую приложение открывает только после подтверждения пользователя: ждем его решения
    answer = via_app(request, answer_wait=CONFIRM_WAIT)
    if answer is None:
        # только вкладкой приложения: там пользователь подтверждает прямой терминал, в iTerm2 этого не было бы
        return tr("Терминал открывается только вкладкой Agentmeister, а эта сессия не во вкладке приложения или "
                  "оно не ответило.",
                  "A terminal opens only as an Agentmeister tab, and this session isn't in an app tab or the app "
                  "didn't answer."), True
    return app_answer(answer, tr("терминал", "a terminal"), target)

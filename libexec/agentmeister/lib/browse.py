"""agentmeister browse и MCP open_browser: окно браузера Agentmeister через proxy, со ссылкой или без нее.

Приложению уходит agentmeister://browse, как от помощника BROWSER. Строгой сессии open закрыт (proxy.py, lsopen:
он выпустил бы любую программу мимо песочницы), поэтому из нее тот же запрос идет файлом, как у open_claude, и
приложение само проверяет адрес и подписку. Помощник BROWSER в строгой сессии зовет этот файл с --agent. Маршрут без
--via берется из MNRH_PROXY или HTTPS_PROXY сессии (порт ее подписки). Каскадом браузер не ходит: страна выхода
сменилась бы посреди входа на сайт. Сессия на каскаде и запуск вне сессии открывают подписку браузера. Мимо proxy ссылка не открывает: напрямую только из листа ⇧⌘B в приложении."""
import os
import re
import subprocess
import sys
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import tr  # noqa: E402

CASCADE = "cascade"

TOOL = {
    "name": "open_browser",
    "description": ("Открыть страницу в браузере Agentmeister, который ходит в сеть через proxy (mihomo). Для страниц, "
                    "которые пользователь должен увидеть или где войти сам: вход, OAuth, проверка сайта глазами. "
                    "Без url откроется стартовая страница со страной и сервером выхода. via это имя подписки proxy, "
                    "по умолчанию подписка этой сессии, а без нее подписка браузера из настроек. place chrome "
                    "открывает отдельный профиль Chrome через тот же proxy вместо окна Agentmeister. Мимо proxy инструмент не открывает. "
                    "Страницу ты не видишь, для снимка есть window_screenshot."),
    "inputSchema": {"type": "object", "properties": {
        "url": {"type": "string", "description": "адрес http или https, можно без https://"},
        "via": {"type": "string", "description": "подписка proxy; без него маршрут этой сессии"},
        "place": {"type": "string", "enum": ["builtin", "chrome"],
                  "description": "builtin окно Agentmeister (по умолчанию), chrome отдельный профиль Chrome"}}},
}


class BrowseError(Exception):
    pass


def address(text):
    """Адрес из строки: домен без схемы получает https://. Пустая строка дает None."""
    text = (text or "").strip()
    if not text:
        return None
    bad = BrowseError(tr(f"Это не адрес http или https: {text}", f"Not an http or https address: {text}"))
    # mailto:, javascript: и другие схемы без //. localhost:8080 остается адресом: после двоеточия цифра
    if "://" not in text and re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:(?!\d)", text):
        raise bad
    url = text if "://" in text else "https://" + text
    try:
        parts = urllib.parse.urlsplit(url)
        parts.port
    except ValueError:  # не число в порту или лишняя квадратная скобка: example.com]
        raise bad
    if parts.scheme.lower() not in ("http", "https") or not parts.hostname or re.search(r"\s", url):
        raise bad
    return url


def session_port(env=None):
    """Порт mihomo, через который идет эта сессия: MNRH_PROXY из proxy_env, без него из HTTPS_PROXY. None вне
    сессии через proxy. Счетчик трафика прямой вкладки (AGENTMEISTER_METER_PORT) тоже стоит в HTTPS_PROXY, но
    это не mihomo."""
    env = os.environ if env is None else env
    own = (env.get("MNRH_PROXY") or "").strip()
    if own.isdigit() and 0 < int(own) < 65536:
        return int(own)
    value = env.get("HTTPS_PROXY") or env.get("https_proxy") or ""
    m = re.match(r"^https?://(?:[^@/]*@)?(?:127\.0\.0\.1|localhost):(\d+)/?$", value.strip())
    if not m or m.group(1) == (env.get("AGENTMEISTER_METER_PORT") or "").strip():
        return None
    return int(m.group(1))


def home(state, names):
    """Подписка браузера: выбранная для него или для всех, а без выбора первая. То же в приложении: BrowserRoute.home."""
    own = (state.get("routes") or {}).get("browser")
    name = state.get("defaultSubscription") if own in (None, "vps") else own[4:] if own.startswith("vps:") else None
    return name if name in names else names[0]


def route(state, via, env=None):
    """Маршрут и порт: (подписка, порт), а (None, порт), когда подписка одна. BrowseError, если открыть нельзя."""
    if not state.get("configured"):
        raise BrowseError(tr("proxy не настроен: agentmeister proxy setup", "the proxy isn't set up: agentmeister proxy setup"))
    subs = state.get("subscriptions") or []
    # своя подписка с портом бывает, только когда подписок больше одной, как в приложении
    named = {s.get("name"): s for s in subs} if len(subs) > 1 else {}
    if via is None:
        port = session_port(env)
        match = next((s for s in named.values() if port and s.get("port") == port), None)
        via = match["name"] if match else CASCADE
    # cascade в --via остался от прежних версий: скрипт с ним открывает подписку браузера
    if via == CASCADE and named:
        via = home(state, list(named))
    if via == CASCADE:
        if state.get("blocked"):
            raise BrowseError(tr("proxy закрыт сторожем: ни один живой сервер не выходит в нужной стране",
                                 "the watcher closed the proxy: no live server exits in the right country"))
        return None, state.get("port") or 17890
    sub = named.get(via)
    if not sub or not sub.get("port"):
        if not named:
            raise BrowseError(tr(f"Подписка одна, --via {via} не нужен", f"There is one subscription, --via {via} isn't needed"))
        choices = ", ".join(sorted(named))
        raise BrowseError(tr(f"Нет подписки {via}. Можно {choices}", f"No subscription {via}. Choices: {choices}"))
    if sub.get("blocked"):
        where = sub.get("country") or "?"
        raise BrowseError(tr(f"{via} закрыта сторожем: нет живого сервера в {where}",
                             f"{via} is closed by the watcher: no live server in {where}"))
    return via, sub["port"]


def link(url, via, chrome, tab=None):
    query = {"url": url or "", "tab": tab or "", "via": via or CASCADE}
    if chrome:
        query["place"] = "chrome"
    return "agentmeister://browse?" + urllib.parse.urlencode(query, quote_via=urllib.parse.quote)


def strict(env=None):
    """Строгая ли это сессия: open в ней закрыт, приложение просим файлом."""
    return (os.environ if env is None else env).get("MNRH_PROXY_STRICT") == "1"


def app_request(url, via, place, env=None):
    """Тот же запрос, что в link, файлом для строгой сессии. Без via приложение берет маршрут вкладки. Папку и path
    запрос не несет: приложение, которое еще не знает browser, ответит bad request, а не откроет Claude."""
    env = os.environ if env is None else env
    request = {"agent": "browser", "url": url or "", "place": place, "from": env.get("AGENTMEISTER_TAB", "").lower()}
    if via:
        request["via"] = via
    return request


def ask_app(request, asker=None):
    """Отдать запрос приложению. BrowseError, если оно закрыто, старое или отказало."""
    if asker is None:
        import claude_open
        asker = claude_open.ask_app
    answer = asker(request)
    if answer is None:
        raise BrowseError(tr("Приложение Agentmeister не ответило. В строгом режиме открыть его из сессии нельзя: "
                             "открой главное окно и повтори.",
                             "The Agentmeister app didn't answer. A strict session can't start it: open its main "
                             "window and try again."))
    if not answer.get("ok"):
        error = answer.get("error") or tr("без причины", "no reason given")
        if error == "bad request":
            error = tr("приложение не знает такой запрос, обнови Agentmeister",
                       "the app doesn't know this request, update Agentmeister")
        raise BrowseError(tr(f"Приложение Agentmeister не открыло страницу: {error}",
                             f"The Agentmeister app didn't open the page: {error}"))


def exit_of(state, via):
    if via is None:
        return state.get("exit")
    sub = next((s for s in state.get("subscriptions") or [] if s.get("name") == via), {})
    return sub.get("exit") or (sub.get("country") or "").upper() or None


def browse(url=None, via=None, chrome=False, state=None, env=None, opener=None, asker=None):
    """Открыть окно и вернуть строку о том, что открыто. BrowseError, если нельзя."""
    env = os.environ if env is None else env
    url = address(url)
    via = (via or "").strip() or None
    if state is None:
        import app_state
        state = app_state.proxy_state()
    sub, port = route(state, via, env)
    if strict(env):
        ask_app(app_request(url, sub or CASCADE, "chrome" if chrome else "builtin", env), asker)
    else:
        run = opener or (lambda u: subprocess.run(["/usr/bin/open", u], capture_output=True, text=True, timeout=20))
        r = run(link(url, sub, chrome, env.get("AGENTMEISTER_TAB", "").lower()))
        if getattr(r, "returncode", 0) != 0:
            raise BrowseError(tr(f"Приложение Agentmeister не открылось: {(r.stderr or '').strip()}",
                                 f"The Agentmeister app didn't open: {(r.stderr or '').strip()}"))
    where = tr("профиле Chrome", "the Chrome profile") if chrome else tr("окне Agentmeister", "the Agentmeister window")
    name = sub or "proxy"
    country = exit_of(state, sub)
    tail = tr(f", выход {country}", f", exit {country}") if country else ""
    page = url or tr("стартовая страница", "start page")
    return tr(f"Открыто в {where}: {page}. Маршрут {name}, 127.0.0.1:{port}{tail}.",
              f"Opened in {where}: {page}. Route {name}, 127.0.0.1:{port}{tail}.")


def handle(a):
    place = a.get("place") or "builtin"
    if place not in ("builtin", "chrome"):
        return tr("place может быть builtin или chrome", "place is builtin or chrome"), True
    try:
        return browse(a.get("url"), a.get("via"), place == "chrome"), False
    except BrowseError as e:
        return str(e), True


USAGE = tr("""agentmeister browse [адрес] [--via <подписка>] [--chrome]

Открывает браузер Agentmeister через proxy. Без адреса откроется страница со страной и сервером выхода.
Без --via подписка этой сессии, а вне сессии и у сессии на подписках по очереди подписка браузера из
настроек, без выбора первая. --chrome открывает отдельный профиль Chrome через тот же proxy. Мимо proxy
команда не открывает, для этого лист ⇧⌘B в приложении.""",
           """agentmeister browse [address] [--via <subscription>] [--chrome]

Opens the Agentmeister browser through the proxy. Without an address it opens a page with the exit country
and server. Without --via this session's subscription; outside a session, or in a session on subscriptions in
order, the browser's subscription from the settings, the first one if none is set. --chrome opens a separate Chrome profile through the same proxy. It never opens around the proxy,
that's the ⇧⌘B sheet in the app.""")


def agent(urls, asker=None):
    """Помощник BROWSER в строгой сессии: agent <ссылка>... Маршрут и место (окно или Chrome) выбирает приложение."""
    try:
        for raw in urls:
            url = address(raw)
            if url:
                ask_app(app_request(url, None, "auto"), asker)
        return 0
    except BrowseError as e:
        print(e, file=sys.stderr)
        return 1


def main(argv):
    if argv[:1] == ["--agent"]:
        return agent(argv[1:])
    url, via, chrome = None, None, False
    args = list(argv)
    while args:
        arg = args.pop(0)
        if arg in ("-h", "--help"):
            print(USAGE)
            return 0
        if arg == "--chrome":
            chrome = True
        elif arg == "--via" and args:
            via = args.pop(0)
        elif arg.startswith("--via="):
            via = arg[6:]
        elif arg.startswith("-") or url is not None:
            print(USAGE, file=sys.stderr)
            return 2
        else:
            url = arg
    try:
        print(browse(url, via, chrome))
        return 0
    except BrowseError as e:
        print(e, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

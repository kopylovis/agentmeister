"""Отправка в ntfy и пресет Tossling. Tossling Server внутри тот же ntfy, поэтому оба канала шлют через post().
Сервер и токен Tossling берутся у команды tossling на этом Mac. Без нее их можно задать вручную:
notify_tossling_server в config и токен публикации в Связке ключей (agentmeister.notify, аккаунт tossling)."""
import base64
import json
import os
import subprocess
import urllib.error
import urllib.parse
import urllib.request

import keychain
from mnrhlib import HOME, read_config, tossling_path, tr, write_config

# Настройки старых версий Tossling (раньше Tossy), если команды tossling нет
LEGACY_CONFIGS = (os.path.join(HOME, ".config", "tossling", "config.json"), os.path.join(HOME, ".config", "tossy", "config.json"))
INSTALL_DOCS = "https://tossling.github.io/docs/install/"
PROJECTS_DOCS = "https://tossling.github.io/docs/server/projects/"
AGENTMEISTER_TOPIC = "agentmeister"
# иконка пуша круглая: Tossling показывает картинку как есть, без своей маски
AGENTMEISTER_ICON = "https://raw.githubusercontent.com/kopylovis/agentmeister/main/docs/icon-round.png"
# До 1.30 токен публикации лежал здесь, аккаунтом был адрес сервера
PUBLISHER_SERVICE = "agentmeister.tossling"
KEYCHAIN_ACCOUNT = "tossling"
MODES = ("off", "away", "always")
BODIES = ("full", "title")


class AlertError(Exception):
    pass


def auth_header(token):
    """Токен ntfy (tk_...) идет как Bearer, пара логин:пароль как Basic."""
    if not token:
        return None
    if ":" in token and not token.startswith("tk_"):
        return "Basic " + base64.b64encode(token.encode()).decode()
    return f"Bearer {token}"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Переадресация это ошибка HTTP. Иначе urllib повторил бы POST как GET без текста, принял страницу за успех и отдал
    новому адресу заголовок с токеном."""

    def redirect_request(self, *args, **kwargs):
        return None


def open_post(req, timeout=15):
    """Отправить запрос канала без перехода по переадресации."""
    return urllib.request.build_opener(NoRedirect).open(req, timeout=timeout)


def redirect_target(e, asked):
    """Разобранный адрес, на который сервер переадресует вместо ответа, или None. e: HTTPError, asked: куда был запрос."""
    location = e.headers.get("Location") if 300 <= e.code < 400 and e.headers else None
    if not location:
        return None
    try:
        to = urllib.parse.urlparse(urllib.parse.urljoin(asked, location))
        return to if to.scheme in ("http", "https") and to.hostname else None
    except ValueError:
        return None


def moved(e, asked, suffix=""):
    """Текст ошибки, если сервер переадресует, иначе пусто. suffix: конец адреса запроса, которого нет в настройках."""
    to = redirect_target(e, asked)
    if not to:
        return ""
    path = to.path[:-len(suffix)] if suffix and to.path.endswith(suffix) else to.path
    url = f"{to.scheme}://{to.netloc.rpartition('@')[2]}{path}".rstrip("/")
    return tr(f"HTTP {e.code}, сервер переадресует на {url}, сообщение не дошло. Если это его новый адрес, укажи его в канале",
              f"HTTP {e.code}, the server redirects to {url}, the message didn't arrive. If this is its new address, set it "
              "in the channel")


def post(server, token, payload):
    """JSON-публикация ntfy: POST на корень сервера, канал в поле topic."""
    headers = {"Content-Type": "application/json"}
    auth = auth_header(token)
    if auth:
        headers["Authorization"] = auth
    req = urllib.request.Request(server, data=json.dumps(payload).encode(), method="POST", headers=headers)
    try:
        with open_post(req) as r:
            return r.status
    except urllib.error.HTTPError as e:
        gone = moved(e, server)
        if gone:
            raise AlertError(gone) from None
        detail = e.read().decode(errors="replace").strip()
        if e.code in (401, 403):
            raise AlertError(tr(f"сервер не пускает в канал {payload.get('topic')}: нужен доступ на запись (HTTP {e.code})",
                                f"the server denies the topic {payload.get('topic')}: write access is needed (HTTP {e.code})"))
        if e.code == 429:
            raise AlertError(tr("сервер ограничил частоту отправки (HTTP 429)", "the server rate limited sending (HTTP 429)"))
        raise AlertError(f"HTTP {e.code} {detail}".strip())
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise AlertError(tr(f"нет связи с сервером: {getattr(e, 'reason', e)}",
                            f"can't reach the server: {getattr(e, 'reason', e)}"))


def payload(topic, message, title="", priority=3, tags=None, click=None, markdown=False, icon=None):
    out = {"topic": topic, "message": message or title or "—", "priority": int(priority)}
    if icon:
        out["icon"] = icon
    if title:
        out["title"] = title
    if tags:
        out["tags"] = list(tags)
    if click:
        out["click"] = click
    if markdown:
        out["markdown"] = True
    return out


def tossling_config():
    path = tossling_path()
    if path:
        try:
            # хук уведомлений живет 10 секунд, и зависшая программа не должна съесть их все
            r = subprocess.run([path, "config", "--json"], capture_output=True, text=True, timeout=5)
            return json.loads(r.stdout or "{}")
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return {}
    for legacy in LEGACY_CONFIGS:
        try:
            with open(legacy) as f:
                return json.load(f)
        except (OSError, ValueError):
            continue
    return {}


def manual_server():
    return read_config().get("notify_tossling_server", "").rstrip("/")


def endpoint():
    """Сервер и токен. Адрес, заданный вручную, важнее адреса из tossling. Токен комнаты из tossling годится,
    только если сервер тот же."""
    conf = tossling_config()
    cli_server = conf.get("server", "").rstrip("/")
    server = manual_server() or cli_server
    token = conf.get("token", "") if server == cli_server else ""
    token = token or publisher_token(server)
    return (server, token) if server and token else None


def source():
    """Откуда настройки: manual, если адрес задан вручную, cli, если взят у tossling, иначе пусто."""
    if not configured():
        return ""
    return "manual" if manual_server() else "cli"


def configured():
    return endpoint() is not None


def publisher_token(server):
    return keychain.find(KEYCHAIN_ACCOUNT) or (keychain.find(server, PUBLISHER_SERVICE) if server else "")


def phone_mode():
    conf = read_config()
    value = conf.get("notify_tossling") or conf.get("notify_phone", "off")
    return value if value in ("away", "always") else "off"


def set_mode(value):
    write_config(notify_tossling=value, notify_phone=None)


def body_mode():
    value = read_config().get("notify_tossling_body", "full")
    return value if value in BODIES else "full"


def publish(topic, message, title="", priority=3, tags=None, click=None, markdown=False):
    target = endpoint()
    if not target:
        raise AlertError(tr(f"Tossling на этом Mac не найден или не подключен к серверу. Как поставить: {INSTALL_DOCS}",
                            f"Tossling isn't installed on this Mac or isn't connected to a server. How to install: "
                            f"{INSTALL_DOCS}"))
    server, token = target
    icon = None
    if topic == AGENTMEISTER_TOPIC:
        token = publisher_token(server) or token
        icon = AGENTMEISTER_ICON
    return post(server, token, payload(topic, message, title, priority, tags, click, markdown, icon))

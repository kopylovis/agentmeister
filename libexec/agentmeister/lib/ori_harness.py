"""Ori Code (агент OpenRouter, команда ori) в agentmeister: запуск в папке проекта, установка и MCP.

agentmeister --harness ori [проект] [-x [подписка] | -d] [-- флаги ori code]   запустить Ori Code
agentmeister --harness ori install                                            поставить ori установщиком OpenRouter
agentmeister --harness ori setup [--remove]                                   MCP agentmeister в Ori Code
agentmeister --harness ori logout                                             выйти из OpenRouter (ori logout)
agentmeister --harness ori usage                                              расход ключа OpenRouter за день, неделю и месяц, JSON
agentmeister --harness ori models [--refresh]                                 каталог моделей OpenRouter для выбора, JSON
agentmeister --harness ori mcp                                                то, что вызывает сам Ori Code

Ori Code работает как клиент и сервер: TUI подключается к серверу хранилища сессий, и этот сервер выполняет
вызовы модели и инструменты. Сервер живет дольше вкладки, и вторая вкладка того же хранилища подключается
к нему же. Поэтому у каждого маршрута agentmeister свои хранилище и сервер (~/.ori/agent/am/<маршрут>/):
вкладка напрямую не должна идти через proxy и песочницу соседней вкладки. Сервер маршрута поднимает
внутренний шаг session уже внутри proxy run, так что он получает proxy и песочницу этого маршрута.
Сессию с другого маршрута session переносит в хранилище своего маршрута: копия ori copy-sessions, затем
удаление из прежнего хранилища, так что у сессии всегда одна живая копия. Переезжают только сессии между
хранилищами маршрутов agentmeister: общее хранилище ori code из обычного терминала (~/.ori/agent/state.db)
agentmeister не читает и не меняет.

Флаги после -- уходят в ori code, кроме двух своих: --prompt <текст> (первый запрос, его отправляет
ori code prompt до открытия TUI) и --session <id> (id новой сессии или той, что продолжить).
"""

import argparse
import hashlib
import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import uuid

from harness_launch import exec_session, launch_args, project_directory
from mnrhlib import CACHE_HOME, CM, HOME, ROOT, app_dir, tr, write_json

ORI_HOME = os.environ.get("AGENTMEISTER_ORI_DIR") or os.path.join(HOME, ".ori")
AGENT_DIR = os.path.join(ORI_HOME, "agent")
ROUTES_DIR = os.path.join(AGENT_DIR, "am")
MCP_FILE = os.path.join(AGENT_DIR, "mcp.json")
MCP = "agentmeister"
MCP_ARGS = ["--harness", "ori", "mcp"]
INSTALL_URL = "https://openrouter.ai/labs/ori/install.sh"
# публичный каталог OpenRouter: без ключа, с ценами. У сервера Ori свой /v1/models, но без цен и постранично
CATALOG_URL = "https://openrouter.ai/api/v1/models"
CATALOG_CACHE = os.path.join(app_dir(CACHE_HOME), "ori-models.json")
CATALOG_TTL = 24 * 3600
# телеметрию ori без спроса не шлем; ORI_NO_ENVIRONMENT_DAEMON: инструменты внутри сервера маршрута, а не в
# общем для всей машины демоне окружения (он тоже пережил бы вкладку). Значения только true и false, 1 ori не берет
ENV = {"ORI_TELEMETRY": "0", "ORI_NO_UPDATE_CHECK": "1", "ORI_NO_ENVIRONMENT_DAEMON": "true"}
# предел длины пути unix-сокета в macOS, длиннее ori не принимает
SOCKET_LIMIT = 103
# команда уведомления Ori Code о конце хода вместо его звука
QUIET_NOTIFY = "/usr/bin/true"
# первый запуск сервера ждет сеть: обертка ori code serve ходит в OpenRouter до старта сервера, и через медленный
# proxy это бывало и дольше 30 с
SERVER_WAIT = 120
SESSION_WAIT = 15
BUSY = ("in_progress", "requires_action")


def executable():
    found = shutil.which("ori")
    if found:
        return found
    local = os.path.join(HOME, ".local", "bin", "ori")
    return local if os.access(local, os.X_OK) else None


def new_session_id():
    return "ses_am" + uuid.uuid4().hex[:20]


def route_slug(net):
    """Имя папки маршрута: direct, proxy (по очереди) или proxy-<подписка>. Непечатное имя подписки
    превращается в хеш, чтобы путь сокета оставался коротким и без странных символов."""
    if not net or net == "direct":
        return "direct"
    sub = net[4:] if net.startswith("vps:") else ""
    if not sub:
        return "proxy"
    safe = re.sub(r"[^a-z0-9-]+", "-", sub.lower()).strip("-")
    if not safe or len(safe) > 24 or safe != sub.lower():
        safe = hashlib.sha256(sub.encode()).hexdigest()[:12]
    return "proxy-" + safe


class Route:
    def __init__(self, folder):
        self.dir = folder
        self.db = os.path.join(folder, "state.db")
        self.store = "sqlite:" + self.db
        self.sock = os.path.join(folder, "ori.sock")
        self.log = os.path.join(folder, "serve.log")

    @classmethod
    def of(cls, net):
        return cls(os.path.join(ROUTES_DIR, route_slug(net)))


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path, timeout=5):
        super().__init__("ori", timeout=timeout)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def request(sock, method, path, timeout=5):
    """(код, JSON или None) запроса к серверу Ori через его сокет. Без сервера OSError."""
    conn = UnixHTTP(sock, timeout)
    try:
        conn.request(method, path)
        response = conn.getresponse()
        body = response.read()
    finally:
        conn.close()
    try:
        return response.status, json.loads(body) if body else None
    except ValueError:
        return response.status, None


def alive(sock):
    try:
        request(sock, "GET", "/v1/server/discover", timeout=2)
        return True
    except OSError:
        return False


def session_status(sock, sid):
    """Статус сессии на сервере: idle, in_progress, requires_action. None, если такой сессии там нет."""
    info = session_info(sock, sid)
    return info.get("status") if info else None


# .zshenv guard: Ori выполняет команды через zsh -l -c, и zsh читает его до команды
GUARD_ZDOTDIR = os.path.join(ROOT, "share", "agentmeister", "ori-zdot")
GUARD_CHECK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "claude_guard.py")


def ori_env(route=None):
    """Окружение ori. С route это окружение сервера маршрута: его наследуют команды Ori, и через ZDOTDIR каждую
    проверяет guard agentmeister (включен ли он, решает сама проверка, так что выключение действует сразу)."""
    env = dict(os.environ)
    env.update(ENV)
    if route is not None and os.path.isfile(os.path.join(GUARD_ZDOTDIR, ".zshenv")):
        env["AGENTMEISTER_ORI_ZDOTDIR"] = os.environ.get("ZDOTDIR", "")
        env["ZDOTDIR"] = GUARD_ZDOTDIR
        env["AGENTMEISTER_ORI_GUARD"] = GUARD_CHECK
        env["AGENTMEISTER_ORI_SOCKET"] = route.sock
    return env


def tui_env():
    """Окружение TUI во вкладке. В конце хода Ori Code сам крякает через afplay, а вкладка уже звучит и шлет
    уведомление через agentmeister (watch), поэтому вместо кряка пустая ORI_NOTIFY_COMMAND. Свою команду
    пользователя не трогаем."""
    env = ori_env()
    env.setdefault("ORI_NOTIFY_COMMAND", QUIET_NOTIFY)
    return env


def ori_code(ori, *args, check=True):
    """ori code <args> без TUI: управление хранилищами. stdout строкой."""
    result = subprocess.run([ori, "code", *args], capture_output=True, text=True, env=ori_env(), timeout=60)
    if check and result.returncode:
        raise ValueError((result.stderr or result.stdout).strip() or f"ori code {args[0]}: {result.returncode}")
    return result.stdout


def target(ori, route):
    """Как обратиться к хранилищу маршрута: через его сервер, если он запущен, иначе к файлу напрямую."""
    return ["--socket", route.sock] if alive(route.sock) else ["--store", route.store]


def listed(ori, where):
    """id сессий хранилища: первая колонка ori code sessions."""
    out = ori_code(ori, "sessions", "--include-archived", *where, check=False)
    return {line.split("\t", 1)[0] for line in out.splitlines() if line.startswith("ses_")}


def other_stores(route):
    """Хранилища других маршрутов agentmeister. Общее хранилище ori code из терминала сюда не входит."""
    found = []
    try:
        names = sorted(os.listdir(ROUTES_DIR))
    except OSError:
        names = []
    for name in names:
        other = Route(os.path.join(ROUTES_DIR, name))
        if other.dir != route.dir and os.path.exists(other.db):
            found.append(other)
    return found


def adopt(ori, route, sid):
    """Перенести сессию sid в хранилище маршрута route, если она лежит в другом. Идущую сессию не трогаем:
    ее держит вкладка другого маршрута, и копия разошлась бы с ней."""
    if os.path.exists(route.db) and sid in listed(ori, target(ori, route)):
        return False
    for other in other_stores(route):
        where = target(ori, other)
        if sid not in listed(ori, where):
            continue
        if where[0] == "--socket" and session_status(other.sock, sid) in BUSY:
            raise ValueError(tr(f"Сессия {sid} сейчас идет в другой вкладке. Продолжить ее на другом маршруте можно, "
                                "когда она остановится.",
                                f"Session {sid} is running in another tab. Continue it on another route once it stops."))
        ori_code(ori, "copy-sessions", "--from", other.store, "--to", route.store, sid)
        ori_code(ori, "debug", "delete-session", *where, sid)
        return True
    return False


def ensure_server(ori, route):
    """Сервер маршрута: уже запущенный или новый. Новый живет, пока к нему подключены вкладки
    (--until-idle), и наследует proxy и песочницу этого запуска."""
    if alive(route.sock):
        return
    with open(route.log, "ab") as log:
        start = log.tell()
        server = subprocess.Popen([ori, "code", "serve", "--until-idle", "--store", route.store, "--socket", route.sock],
                                  stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=ori_env(route),
                                  start_new_session=True)
    began = time.monotonic()
    told = False
    while time.monotonic() - began < SERVER_WAIT:
        if alive(route.sock):
            if told:
                print(tr("сервер готов", "the server is ready"), file=sys.stderr, flush=True)
            return
        if server.poll() is not None:
            # другой сервер мог занять это хранилище раньше нас: тогда наш выходит, а сокет отвечает
            if alive(route.sock):
                return
            raise ValueError(tr(f"Сервер Ori Code завершился с кодом {server.returncode}: {log_tail(route.log, start)}",
                                f"The Ori Code server exited with code {server.returncode}: {log_tail(route.log, start)}"))
        if not told and time.monotonic() - began > 3:
            print(tr("Ori Code: запускаю сервер маршрута, первый запуск ждет сеть...",
                     "Ori Code: starting the route server, the first start waits for the network..."),
                  file=sys.stderr, flush=True)
            told = True
        time.sleep(0.2)
    raise ValueError(tr(f"Сервер Ori Code не ответил за {SERVER_WAIT} с, подробности в {route.log}",
                        f"The Ori Code server didn't answer in {SERVER_WAIT} s, see {route.log}"))


def log_tail(path, start, lines=5):
    """Последние строки лога этого запуска сервера, для сообщения об ошибке."""
    try:
        with open(path, "rb") as f:
            f.seek(start)
            text = f.read().decode(errors="replace")
    except OSError:
        return path
    tail = [line for line in text.splitlines() if line.strip()][-lines:]
    return "\n".join(tail) or path


def send_prompt(ori, route, sid, cwd, prompt, model_flags):
    """Первый запрос: TUI Ori Code не берет его аргументом, поэтому его отправляет ori code prompt в фоне,
    а TUI подключается к уже идущей сессии и показывает ответ."""
    with open(os.path.join(route.dir, "prompt.log"), "ab") as log:
        subprocess.Popen([ori, "code", *model_flags, "prompt", "--socket", route.sock, "--session", sid, "--cwd", cwd, prompt],
                         stdin=subprocess.DEVNULL, stdout=log, stderr=log, env=ori_env(), start_new_session=True)
    deadline = time.monotonic() + SESSION_WAIT
    while time.monotonic() < deadline:
        if session_status(route.sock, sid):
            return
        time.sleep(0.2)


def session_info(sock, sid):
    """Сводка сессии с сервера: status, title, preview, default_thread_id. None без сессии или сервера."""
    try:
        code, data = request(sock, "GET", f"/v1/agents/sessions/{sid}")
    except OSError:
        return None
    if code != 200 or not isinstance(data, dict):
        return None
    data = data.get("session", data)
    return data if isinstance(data, dict) else None


def question(sock, sid):
    """Текст вопроса, которого ждет сессия (ask_user): вопрос и варианты. Он есть только в снимке потока событий
    (документ core.run, waits), поэтому читаем первое событие потока и закрываем его."""
    try:
        conn = UnixHTTP(sock, 3)
        conn.request("GET", f"/v1/agents/sessions/{sid}/events")
        response = conn.getresponse()
        if response.status != 200:
            return ""
        for _ in range(200):
            line = response.fp.readline(4_000_000)
            if not line:
                break
            if line.startswith(b"data:"):
                snapshot = json.loads(line[5:])
                break
        else:
            return ""
        conn.close()
    except (OSError, ValueError):
        return ""
    parts = []
    for doc in snapshot.get("documents") or []:
        if not isinstance(doc, dict) or doc.get("kind") != "core.run" or not isinstance(doc.get("value"), dict):
            continue
        for wait in doc["value"].get("waits") or []:
            for q in ((wait.get("prompt") or {}).get("questions") or []) if isinstance(wait, dict) else []:
                text = q.get("question") or ""
                labels = [o.get("label") for o in q.get("options") or [] if isinstance(o, dict) and o.get("label")]
                parts.append(text + (" (" + " / ".join(labels) + ")" if labels else ""))
    return "\n".join(p for p in parts if p)


def last_reply(sock, sid, thread):
    """Последний ответ ассистента в треде: текст для уведомления о готовом ходе."""
    if not thread:
        return ""
    try:
        code, data = request(sock, "GET", f"/v1/agents/sessions/{sid}/threads/{thread}/items?limit=10&order=desc")
    except OSError:
        return ""
    for item in (data or {}).get("data") or [] if code == 200 and isinstance(data, dict) else []:
        if isinstance(item, dict) and item.get("type") == "message" and item.get("role") == "assistant":
            return "".join(c.get("text", "") for c in item.get("content") or []
                           if isinstance(c, dict) and c.get("type") == "output_text").strip()
    return ""


def events_for(previous, status):
    """События уведомлений, как у хуков Codex, по смене статуса сессии Ori: ход начался (UserPromptSubmit),
    агент спрашивает (вопрос) или ход закончился (Stop). Ответ на вопрос снова начинает ход."""
    if status == previous or status is None:
        return []
    if status == "in_progress":
        return ["UserPromptSubmit"]
    if status == "requires_action":
        return ["Question"]
    if status == "idle" and previous == "in_progress":
        return ["Stop"]
    return []


def pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def notify_event(event, sid, cwd, info, sock):
    import notify
    payload = {"session_id": sid, "cwd": cwd, "title": (info or {}).get("title") or (info or {}).get("preview") or ""}
    if event == "Question":
        payload.update(hook_event_name="Notification", notification_type="agent_needs_input",
                       message=question(sock, sid))
    elif event == "Stop":
        payload.update(hook_event_name="Stop",
                       last_assistant_message=last_reply(sock, sid, (info or {}).get("default_thread_id")))
    else:
        payload["hook_event_name"] = event
    notify.hook(ori=True, payload=payload)


def watch(argv):
    """Наблюдатель вкладки: пока жив TUI (pid), раз в секунду смотрит статус сессии на сервере и отдает
    смены статуса в notify, как хуки других агентов. Хуков у Ori нет, это их замена."""
    parser = argparse.ArgumentParser(prog="ori_harness.py watch")
    parser.add_argument("--socket", required=True)
    parser.add_argument("--session", required=True)
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--cwd", required=True)
    parser.add_argument("--interval", type=float, default=1.0)
    args = parser.parse_args(argv)
    previous = None
    while pid_alive(args.pid):
        info = session_info(args.socket, args.session)
        status = info.get("status") if info else None
        for event in events_for(previous, status):
            try:
                notify_event(event, args.session, args.cwd, info, args.socket)
            except Exception:  # noqa: BLE001 — уведомление не должно ронять наблюдателя
                pass
        if status is not None:
            previous = status
        time.sleep(args.interval)
    return 0


def start_watcher(route, sid, cwd):
    """Наблюдатель в фоне, со своим сеансом: TUI займет этот процесс через exec, а наблюдатель следит за его pid."""
    subprocess.Popen([sys.executable, os.path.abspath(__file__), "watch", "--socket", route.sock, "--session", sid,
                      "--pid", str(os.getpid()), "--cwd", cwd],
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)


def split_flags(flags):
    """(свои флаги: prompt, session; флаги ori code: --model и --reasoning-effort первыми, остальное за ними).
    ori code понимает свои флаги только до первого чужого, дальше все уходит в сам Ori Code."""
    prompt = session = None
    first, rest = [], []
    i = 0
    while i < len(flags):
        flag = flags[i]
        value = flags[i + 1] if i + 1 < len(flags) else None
        name, eq, inline = flag.partition("=")
        if name in ("--prompt", "--session", "--model", "--reasoning-effort") and (eq or value is not None):
            val = inline if eq else value
            if name == "--prompt":
                prompt = val
            elif name == "--session":
                session = val
            else:
                first += [name, val]
            i += 1 if eq else 2
            continue
        rest.append(flag)
        i += 1
    return prompt, session, first, rest


def session_step(argv):
    """Внутренний шаг вкладки, уже внутри proxy run: папка маршрута, перенос сессии, сервер, запрос, TUI."""
    parser = argparse.ArgumentParser(prog="ori_harness.py session")
    parser.add_argument("--ori", required=True)
    parser.add_argument("--dir", required=True)
    parser.add_argument("--cwd", required=True)
    parser.add_argument("--session", required=True)
    parser.add_argument("--prompt")
    args, rest = parser.parse_known_args(argv)
    if rest[:1] == ["--"]:
        rest = rest[1:]
    _, _, model_flags, passthrough = split_flags(rest)
    route = Route(args.dir)
    os.makedirs(route.dir, mode=0o700, exist_ok=True)
    adopt(args.ori, route, args.session)
    ensure_server(args.ori, route)
    start_watcher(route, args.session, args.cwd)
    if args.prompt:
        send_prompt(args.ori, route, args.session, args.cwd, args.prompt, model_flags)
    cmd = [args.ori, "code", *model_flags, "--session", args.session, "--socket", route.sock, *passthrough]
    os.execvpe(cmd[0], cmd, tui_env())


def launch(argv):
    args, forwarded = launch_args(argv, harness="ori",
                                  description=tr("Запуск Ori Code в папке проекта (экспериментально).", "Launch Ori Code in a project folder (experimental)."))
    ori = executable()
    if not ori:
        raise ValueError(tr("Команда ori не найдена. Установи ее: agentmeister --harness ori install.",
                            "The ori command is missing. Install it: agentmeister --harness ori install."))
    cwd = project_directory(args.project) if args.project else os.getcwd()
    net = args.net or "direct"
    prompt, session, model_flags, passthrough = split_flags(forwarded)
    route = Route.of(net)
    if len(route.sock.encode()) > SOCKET_LIMIT:
        raise ValueError(tr(f"Путь сокета Ori длиннее {SOCKET_LIMIT} байт: {route.sock}",
                            f"The Ori socket path is longer than {SOCKET_LIMIT} bytes: {route.sock}"))
    os.makedirs(route.dir, mode=0o700, exist_ok=True)
    step = [sys.executable, os.path.abspath(__file__), "session", "--ori", ori, "--dir", route.dir, "--cwd", cwd,
            "--session", session or new_session_id()]
    if prompt:
        step += [f"--prompt={prompt}"]  # отдельным словом argparse не взял бы текст с дефиса
    step += ["--", *model_flags, *passthrough]
    exec_session(step, cwd, args.mode, net, unix_dirs=[route.dir])


def catalog_entry(model):
    """Модель для выбора в приложении: только те, что умеют вызывать инструменты (без них агент не работает).
    :batch и псевдонимы ~…-latest не нужны: первые для пакетных запросов, вторые дублируют настоящие модели.
    Цена в долларах за миллион токенов, у openrouter/auto ее нет (None)."""
    mid = model.get("id")
    if not isinstance(mid, str) or mid.endswith(":batch") or mid.startswith("~"):
        return None
    if mid != "openrouter/auto" and "tools" not in (model.get("supported_parameters") or []):
        return None
    pricing = model.get("pricing") or {}

    def per_million(key):
        try:
            value = float(pricing.get(key))
        except (TypeError, ValueError):
            return None
        return None if value < 0 else round(value * 1_000_000, 6)
    price_in, price_out = per_million("prompt"), per_million("completion")
    return {"id": mid, "name": model.get("name") or mid, "input": price_in, "output": price_out,
            "context": model.get("context_length") if isinstance(model.get("context_length"), int) else None,
            "free": mid.endswith(":free") or (price_in == 0 and price_out == 0)}


def fetch_catalog():
    import urllib.request
    # urllib берет HTTPS_PROXY из окружения: под proxy run запрос идет через mihomo
    request = urllib.request.Request(CATALOG_URL, headers={"Accept": "application/json", "User-Agent": "agentmeister"})
    with urllib.request.urlopen(request, timeout=20) as response:
        data = json.loads(response.read(20_000_000))
    models = [m for m in (catalog_entry(x) for x in data.get("data") or [] if isinstance(x, dict)) if m]
    models.sort(key=lambda m: (m["id"] != "openrouter/auto", m["id"]))
    return models


def models(argv):
    """Каталог моделей JSON: {"models": [...], "fetchedAt": время, "stale": true, если сеть не ответила и отдан
    старый кеш}. Кеш на сутки, --refresh берет заново."""
    parser = argparse.ArgumentParser(prog="agentmeister --harness ori models",
                                     description=tr("Каталог моделей OpenRouter для выбора модели Ori Code, JSON.",
                                                    "The OpenRouter model catalog for picking an Ori Code model, JSON."))
    parser.add_argument("--refresh", action="store_true")
    refresh = parser.parse_args(argv).refresh
    cached = None
    try:
        with open(CATALOG_CACHE) as f:
            cached = json.load(f)
    except (OSError, ValueError):
        pass
    fresh = isinstance(cached, dict) and time.time() - cached.get("fetchedAt", 0) < CATALOG_TTL
    if fresh and not refresh:
        print(json.dumps(dict(cached, stale=False)))
        return 0
    try:
        out = {"models": fetch_catalog(), "fetchedAt": time.time()}
    except (OSError, ValueError, AttributeError) as error:
        if isinstance(cached, dict) and cached.get("models"):
            print(json.dumps(dict(cached, stale=True)))
            return 0
        raise ValueError(tr(f"Каталог моделей OpenRouter недоступен: {error}",
                            f"The OpenRouter model catalog is unavailable: {error}"))
    os.makedirs(os.path.dirname(CATALOG_CACHE), exist_ok=True)
    write_json(CATALOG_CACHE, out)
    print(json.dumps(dict(out, stale=False)))
    return 0


def usage():
    """Расход ключа OpenRouter: его отдает сам сервер Ori (/v1/server/openrouter-key), ключ agentmeister не нужен.
    Сервер нужен любой запущенный, у всех маршрутов ключ один. Без сервера {"available": false}."""
    try:
        names = sorted(os.listdir(ROUTES_DIR))
    except OSError:
        names = []
    for name in names:
        route = Route(os.path.join(ROUTES_DIR, name))
        if not alive(route.sock):
            continue
        try:
            code, data = request(route.sock, "GET", "/v1/server/openrouter-key")
        except OSError:
            continue
        if code == 200 and isinstance(data, dict):
            keys = ("usage", "usage_daily", "usage_weekly", "usage_monthly", "limit", "limit_remaining", "is_free_tier")
            print(json.dumps(dict({k: data.get(k) for k in keys}, available=True)))
            return 0
    print(json.dumps({"available": False}))
    return 0


def install(argv):
    argparse.ArgumentParser(prog="agentmeister --harness ori install",
                            description=tr("Установить ori установщиком OpenRouter.",
                                           "Install ori with the OpenRouter installer.")).parse_args(argv)
    ori = executable()
    if not ori:
        print(tr("Ставлю ori установщиком OpenRouter...", "Installing ori with the OpenRouter installer..."), flush=True)
        # телеметрию установки ori без спроса не шлем
        env = dict(os.environ, ORI_TELEMETRY="0")
        result = subprocess.run(["/bin/bash", "-c", f"curl -fsSL --proto '=https' {INSTALL_URL} | bash"], env=env)
        if result.returncode:
            return result.returncode
        ori = executable()
        if not ori:
            print(tr("После установки команда ori не найдена.", "ori was installed but the ori command is missing."),
                  file=sys.stderr)
            return 1
    return subprocess.run([ori, "version", "--semver"], env=ori_env()).returncode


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
        raise ValueError(tr(f"{path}: ожидался объект JSON", f"{path}: expected a JSON object"))
    return data


def configure_mcp(remove):
    data = read_json(MCP_FILE)
    servers = data.get("mcpServers")
    if servers is None:
        servers = data["mcpServers"] = {}
    if not isinstance(servers, dict):
        raise ValueError(tr(f"{MCP_FILE}: mcpServers должен быть объектом", f"{MCP_FILE}: mcpServers must be an object"))
    current = servers.get(MCP)
    if current is not None and not (isinstance(current, dict) and current.get("args") == MCP_ARGS):
        print(tr(f"В {MCP_FILE} уже есть чужой сервер {MCP}, оставил его.",
                 f"{MCP_FILE} already has a foreign server {MCP}, kept it."), file=sys.stderr)
        return False
    if remove:
        if current is None:
            return False
        del servers[MCP]
    else:
        entry = {"command": CM, "args": MCP_ARGS}
        if current == entry:
            return False
        servers[MCP] = entry
    os.makedirs(AGENT_DIR, mode=0o700, exist_ok=True)
    write_json(MCP_FILE, data, mode=0o600, newline=True, keep=True, indent=2, ensure_ascii=False)
    return True


def setup(argv):
    parser = argparse.ArgumentParser(prog="agentmeister --harness ori setup",
                                     description=tr("MCP agentmeister в Ori Code (экспериментально).", "The agentmeister MCP in Ori Code (experimental)."))
    parser.add_argument("--remove", action="store_true")
    remove = parser.parse_args(argv).remove
    configure_mcp(remove)
    print(tr("MCP agentmeister убран из Ori Code." if remove else
             "В Ori Code стоит MCP agentmeister. Новые серверы Ori Code подхватят его сами.",
             "The agentmeister MCP is removed from Ori Code." if remove else
             "Ori Code has the agentmeister MCP. New Ori Code servers pick it up."))
    return 0


def main(argv):
    try:
        if argv[:1] == ["install"]:
            return install(argv[1:])
        if argv == ["usage"]:
            return usage()
        if argv == ["logout"]:
            # не через песочницу proxy: файлы входа ori закрыты для сессий
            ori = executable()
            if not ori:
                raise ValueError(tr("Команда ori не найдена.", "The ori command is missing."))
            return subprocess.run([ori, "logout"], env=ori_env()).returncode
        if argv[:1] == ["setup"]:
            return setup(argv[1:])
        if argv[:1] == ["session"]:
            return session_step(argv[1:])
        if argv[:1] == ["models"]:
            return models(argv[1:])
        if argv[:1] == ["watch"]:
            return watch(argv[1:])
        if argv == ["mcp"]:
            # инструменты как у Codex и agy: без перезапуска и /slim, которые умеет только Claude Code
            os.environ["MNRH_MCP_HARNESS"] = "ori"
            from mcp_server import mcp
            mcp()
            return 0
        launch(argv)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

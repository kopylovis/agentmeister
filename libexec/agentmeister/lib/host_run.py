"""Команды из белого списка, которые сессия через proxy запускает вне своей песочницы.

Сессию -x macOS держит в sandbox-exec. Внутри нее не работают программы со своей песочницей
(xcodebuild с пакетами Swift и макросами) и программы, которым нужна прямая сеть (firebase-tools).
Исполнитель запускается вместе с сессией через proxy еще до песочницы и слушает Unix-сокет.
Сессия просит его выполнить команду по имени. Список команд лежит в папке, куда песочница
сессии писать не дает. Сессия может попросить исполнитель добавить или удалить команду, но запись
меняется, только когда человек нажмет "Разрешить" в окне на маке.

Папки списка и сокета и все папки над ними песочница не дает переименовать или подменить ссылкой,
а исполнитель читает список, только если на пути к нему нет ссылок пользователя и файл никто, кроме
владельца, не может менять.

Список защищает от случайного прямого трафика, а не от агента, который поправит скрипт релиза:
команда выполняет то, что лежит в проекте. И песочница не граница для кода: сессия может писать
~/.zshrc, хуки git, настройки Claude и другие файлы, которые потом выполнятся вне нее.
"""
import fcntl
import hashlib
import io
import json
import os
import re
import select
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import BAD, HOME, OK, WARN, add_log, drop_proxy_locale, drop_proxy_tz, paint, tilde, tr  # noqa: E402

from mnrhlib import CACHE_HOME, CONFIG_HOME, STATE_HOME, app_dir  # noqa: E402
import host_runs  # noqa: E402
CONF_DIR = os.path.join(app_dir(CONFIG_HOME), "host-run")
COMMANDS = os.path.join(CONF_DIR, "commands.json")
STATE = os.path.join(app_dir(STATE_HOME), "host-run")
SOCK = os.path.join(STATE, "host-run.sock")
PIDFILE = os.path.join(STATE, "host-run.pid")
# ensure() только что запустил исполнитель, а сокет еще не слушает: {"pid", "at"}. Приложение показывает
# "host-run запускается", а не "не запущен". Исполнитель убирает файл, как только начал слушать
STARTING = os.path.join(STATE, "host-run.starting")
STARTING_FOR = 30  # дольше этого запуск уже не считается идущим
LOG = os.path.join(STATE, "host-run.log")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
VERSION_FILE = os.path.join(ROOT, "VERSION")
CONFIRM_SRC = os.path.join(ROOT, "share", "agentmeister", "confirm", "main.swift")
CONFIRM_DIR = os.path.join(STATE, "confirm")  # сборка окна там, куда сессия писать не может
CONFIRM_TIMEOUT = 120
# Тот же запрос для телефона (приложение Agentmeister показывает его как запрос разрешения). Папка в STATE: сессия
# сюда писать не может, как и в папку ответов приложения (remote_approve.ANSWERS_DIR), поэтому ни запрос, ни ответ
# из песочницы не подделать.
PHONE_DIR = os.path.join(STATE, "phone")
# Просьбы сессий открыть вкладку в приложении Agentmeister. Кладет их сюда исполнитель, а сессия в песочнице не может:
# поэтому приложение верит полю asker, по нему и берутся вкладка и строгость.
APP_OPEN = os.path.join(STATE, "app-open")
APP_ANSWER_MAX = 180  # дольше ответа приложения не ждем, что бы ни попросила сессия
RESERVED = ("list", "status", "serve", "stop", "help", "-h", "--help", "add", "remove", "open")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
EDITS = ("add", "remove")
OPS = (*EDITS, "open", "app", "cancel")
# слова, занятые позже имен в чужих списках: новую команду так не назвать, а старая работает как раньше
TAKEN = (*RESERVED, "log")
# Переменные proxy сессии: команда из списка ходит в сеть напрямую, как в обычном терминале.
PROXY_VARS = ("HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "all_proxy",
              "no_proxy", "MNRH_PROXY", "MNRH_PROXY_SUB", "MNRH_PROXY_DNS", "PROMPTSILL_PROXY_LABEL", "PROMPTSILL_PROXY_DETAIL", "PROMPTSILL_PROXY_URL", "PROMPTSILL_PROXY_FILE",
              "AGENTMEISTER_METER_PORT", "MNRH_PROXY_STRICT")
MAX_REQUEST = 256 * 1024
EXAMPLE = """{
  "commands": {
    "myapp-beta": {"cwd": "~/Developer/myapp", "run": ["bundle", "exec", "fastlane", "ios_beta"]},
    "myapp-firebase": {"cwd": "~/Developer/myapp", "run": ["bundle", "exec", "fastlane", "upload"],
                          "args": true}
  }
}"""


class RuleError(Exception):
    pass


def code_hash():
    """Хеш кода исполнителя и исходника окна: исполнитель перезапускается, когда они поменялись, даже без новой
    версии. Перезапуск делает только лаунчер новой сессии, работающий исполнитель окно не пересобирает."""
    h = hashlib.sha256()
    here = os.path.dirname(os.path.abspath(__file__))
    for path in [os.path.join(here, n) for n in ("host_run.py", "host_runs.py", "claude_open.py", "launch_policy.py",
                                                      "restart_job.py", "mnrhlib.py")] + [CONFIRM_SRC]:
        try:
            with open(path, "rb") as f:
                h.update(f.read())
        except OSError:
            h.update(b"?")
    return h.hexdigest()[:16]


CODE = code_hash()


def version():
    try:
        with open(VERSION_FILE) as f:
            return f.read().strip()
    except OSError:
        return "?"


def load(path=None):
    """Имя команды -> {"cwd", "run", "args"}. Ошибка в файле — RuleError с понятным текстом."""
    path = str(path or COMMANDS)
    try:
        data = json.loads(read_trusted(path))
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as e:
        raise RuleError(tr(f"{tilde(path)} не читается: {e}", f"can't read {tilde(path)}: {e}"))
    return parse(data, path)


def parse(data, path):
    commands = data.get("commands") if isinstance(data, dict) else None
    if not isinstance(commands, dict):
        raise RuleError(tr(f"в {tilde(path)} нет объекта commands", f"{tilde(path)} has no commands object"))
    rules = {}
    for name, rule in commands.items():
        run = rule.get("run") if isinstance(rule, dict) else None
        cwd = rule.get("cwd") if isinstance(rule, dict) else None
        if name in RESERVED or not name or name.startswith("-"):
            raise RuleError(tr(f"имя {name!r} занято командами host-run", f"the name {name!r} is taken by host-run itself"))
        if not (isinstance(run, list) and run and all(isinstance(a, str) and a for a in run)):
            raise RuleError(tr(f"{name}: run должен быть непустым списком строк", f"{name}: run must be a non-empty list of strings"))
        if not isinstance(cwd, str) or not cwd:
            raise RuleError(tr(f"{name}: нужна папка cwd", f"{name}: cwd folder is required"))
        cwd = os.path.expanduser(cwd)
        if not os.path.isabs(cwd):
            raise RuleError(tr(f"{name}: cwd должен быть полным путем", f"{name}: cwd must be an absolute path"))
        rules[name] = {"cwd": cwd, "run": run, "args": rule.get("args") is True}
    return rules


def resolve(name, args, rules):
    rule = rules.get(name)
    if not rule:
        known = ", ".join(sorted(rules)) or tr("список пуст", "the list is empty")
        raise RuleError(tr(f"команды {name!r} нет в {tilde(COMMANDS)} ({known})", f"no command {name!r} in {tilde(COMMANDS)} ({known})"))
    if args and not rule["args"]:
        raise RuleError(tr(f"{name} запускается без аргументов, в списке у нее нет \"args\": true",
                           f"{name} takes no arguments, its entry has no \"args\": true"))
    if not all(isinstance(a, str) for a in args):
        raise RuleError(tr("аргументы должны быть строками", "arguments must be strings"))
    return rule["run"] + list(args), rule["cwd"]


def command_env(base=None):
    env = dict(os.environ if base is None else base)
    for name in PROXY_VARS:
        env.pop(name, None)
    # исполнитель поднимается из proxy-сессии и наследует ее часовой пояс страны выхода, командам он не нужен
    drop_proxy_tz(env)
    # и язык страны выхода: команда получает LANG и LC_ALL, какие были у Mac
    return drop_proxy_locale(env)


MAX_COMMANDS = 1 << 20


def trusted_dir(path):
    """Дескриптор папки файла path, если на пути к ней нет ссылок, кроме системных (их владелец root),
    папки принадлежат этому пользователю или root и писать в них больше никто не может. Иначе OSError."""
    path = os.path.abspath(path)
    uid = os.getuid()
    parts = path.strip("/").split("/")
    current = ""
    for part in parts[:-1]:
        current += "/" + part
        info = os.lstat(current)
        if stat.S_ISLNK(info.st_mode):
            if info.st_uid != 0:
                raise OSError(tr(f"{tilde(current)} — символическая ссылка, укажи настоящий путь",
                                  f"{tilde(current)} is a symlink, use the real path"))
            continue
        if info.st_uid not in (0, uid):
            raise OSError(tr(f"папка {tilde(current)} чужая", f"{tilde(current)} belongs to another user"))
        if info.st_mode & 0o022 and not (info.st_uid == 0 and info.st_mode & stat.S_ISVTX):
            raise OSError(tr(f"в папку {tilde(current)} могут писать другие", f"others can write to {tilde(current)}"))
    # системные ссылки раскрыты заранее; дальше каждую папку открываем без перехода по ссылкам
    real = os.path.realpath(os.path.dirname(path))
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in real.strip("/").split("/") if real != "/" else []:
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = nxt
    except BaseException:
        os.close(fd)
        raise
    return fd


def read_trusted(path):
    """Текст списка команд, если подменить его сессия не могла: папки как в trusted_dir, файл принадлежит
    этому пользователю и писать в него больше никто не может. Иначе OSError с причиной. Файла нет:
    FileNotFoundError."""
    fd = trusted_dir(path)
    try:
        file_fd = os.open(os.path.basename(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
    finally:
        os.close(fd)
    with os.fdopen(file_fd, "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode):
            raise OSError(tr("это не обычный файл", "not a regular file"))
        if info.st_uid != os.getuid():
            raise OSError(tr("файл принадлежит другому пользователю", "the file belongs to another user"))
        if info.st_mode & 0o022:
            raise OSError(tr("в файл могут писать другие, нужно chmod 600", "others can write to the file, run chmod 600"))
        data = f.read(MAX_COMMANDS + 1)
    if len(data) > MAX_COMMANDS:
        raise OSError(tr("файл больше мегабайта", "the file is over a megabyte"))
    return data.decode("utf-8")


def parents(*folders):
    """Папки над folders: и путь как есть, и после раскрытия ссылок, без корня и без повторов."""
    out = []
    for folder in folders:
        for base in (os.path.abspath(folder), os.path.realpath(folder)):
            parent = os.path.dirname(base)
            while parent != "/" and parent not in out:
                out.append(parent)
                parent = os.path.dirname(parent)
    return out


def protected_parents():
    """Папки над списком и сокетом."""
    return parents(CONF_DIR, STATE)


def sandbox_profile_lines():
    """Для профиля сессии: список и сокет исполнителя менять нельзя, подключаться к сокету можно. Жесткая
    ссылка на файл из этих папок писала бы в него же, поэтому их тоже нельзя. pid-файл исполнитель держит
    под flock, а flock берется и на файле, открытом только для чтения, так что сессия его даже не читает.
    Вывод прошлых запусков (host_runs) сессия тоже не читает: в нем бывают секреты чужих команд.
    Папки над ними нельзя переименовать, удалить или заменить ссылкой, иначе исполнитель прочитал бы чужой список."""
    up = " ".join(f'(literal (param "HOST_RUN_UP{i}"))' for i in range(len(protected_parents())))
    return ['(deny file-write* file-link (subpath (param "HOST_RUN_CONF")) (subpath (param "HOST_RUN_STATE")))',
            '(deny file-read* (literal (param "HOST_RUN_PID")))',
            '(deny file-read* (subpath (param "HOST_RUN_RUNS")))',
            f"(deny file-write* {up})"]


def sandbox_params():
    params = ["-D", f"HOST_RUN_CONF={os.path.realpath(CONF_DIR)}", "-D", f"HOST_RUN_STATE={os.path.realpath(STATE)}",
              "-D", f"HOST_RUN_PID={os.path.realpath(PIDFILE)}", "-D", f"HOST_RUN_RUNS={os.path.realpath(host_runs.RUNS)}"]
    for i, parent in enumerate(protected_parents()):
        params += ["-D", f"HOST_RUN_UP{i}={parent}"]
    return params


# Кадры по сокету: тип (1 байт) и длина (4 байта). o вывод, e сообщение исполнителя, x код выхода, v версия.
def send_frame(conn, kind, payload):
    conn.sendall(struct.pack(">cI", kind, len(payload)) + payload)


def recv_exact(conn, size):
    data = b""
    while len(data) < size:
        chunk = conn.recv(size - len(data))
        if not chunk:
            return None
        data += chunk
    return data


def recv_frame(conn):
    head = recv_exact(conn, 5)
    if head is None:
        return None, None
    kind, size = struct.unpack(">cI", head)
    payload = recv_exact(conn, size) if size else b""
    return (kind, payload) if payload is not None else (None, None)


def log(text):
    add_log(LOG, text)


def nested_sandbox_ok():
    """Исполнитель имеет смысл только вне песочницы: тогда sandbox-exec внутри него работает."""
    try:
        return subprocess.run(["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)", "/usr/bin/true"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False

# Правка списка по просьбе сессии. Сессия присылает имя и команду, исполнитель показывает окно и, если человек
# нажал "Разрешить", сам пишет commands.json. Подтвердить из сессии нельзя: окно принимает только настоящий клик.

class Change:
    def __init__(self, op, name, old, new, raw, data):
        self.op, self.name, self.old, self.new, self.raw, self.data = op, name, old, new, raw, data


def read_list(path):
    """(текст, данные) списка; файла нет: (None, пустой список)."""
    try:
        raw = read_trusted(path)
    except FileNotFoundError:
        return None, {"commands": {}}
    except OSError as e:
        raise RuleError(tr(f"{tilde(path)} не читается: {e}", f"can't read {tilde(path)}: {e}"))
    try:
        data = json.loads(raw)
    except ValueError as e:
        raise RuleError(tr(f"{tilde(path)} не читается: {e}", f"can't read {tilde(path)}: {e}"))
    parse(data, path)
    return raw, data


def plan_change(request, path):
    """Что поменять в списке по запросу add или remove. Ошибки запроса и дубль имени: RuleError."""
    op, entry = request.get("op"), request.get("command")
    if op not in EDITS or not isinstance(entry, dict):
        raise RuleError(tr("плохой запрос", "bad request"))
    name = entry.get("name")
    if not isinstance(name, str) or not NAME.fullmatch(name) or name in TAKEN and (op == "add" or name in RESERVED):
        reserved = ", ".join(n for n in TAKEN if n[0] != "-")
        raise RuleError(tr(f"имя {name!r} не подходит: латиница, цифры, точка, дефис и _, до 64 знаков, не {reserved}",
                           f"bad name {name!r}: Latin letters, digits, dot, hyphen and _, up to 64 characters, "
                           f"not {reserved}"))
    # одиночные суррогаты не кодируются в UTF-8: окно показало бы U+FFFD, а запись упала бы уже после "Разрешить"
    for text in [name] + [v for v in (entry.get("cwd"), *(entry.get("run") or [])) if isinstance(v, str)]:
        try:
            text.encode("utf-8")
        except UnicodeEncodeError:
            raise RuleError(tr("в записи есть символ, который нельзя записать в UTF-8",
                               "the entry has a character that can't be written as UTF-8"))
    raw, data = read_list(path)
    commands = data["commands"]
    old = commands.get(name)
    if op == "remove":
        if old is None:
            raise RuleError(tr(f"команды {name} нет в списке", f"no command {name} in the list"))
        new = None
        del commands[name]
    else:
        cwd, run = entry.get("cwd"), entry.get("run")
        if not isinstance(cwd, str) or not os.path.isabs(cwd):
            raise RuleError(tr("нужна папка --cwd полным путем", "--cwd must be an absolute path"))
        cwd = os.path.normpath(cwd)
        if not os.path.isdir(cwd):
            raise RuleError(tr(f"папки {tilde(cwd)} нет", f"no folder {tilde(cwd)}"))
        if not (isinstance(run, list) and run and all(isinstance(a, str) and a for a in run)):
            raise RuleError(tr("после --run нужна программа и, если надо, ее аргументы",
                               "--run needs a program and, if needed, its arguments"))
        new = {"cwd": tilde(cwd), "run": run}
        if entry.get("args") is True:
            new["args"] = True
        if old is not None and old == new:
            return Change("same", name, old, new, raw, data)
        if old is not None and request.get("replace") is not True:
            raise RuleError(tr(f"{name} уже есть в списке ({describe(old)}), заменить можно с --replace",
                               f"{name} is already in the list ({describe(old)}), use --replace to replace it"))
        commands[name] = new
    parse(data, path)
    return Change(op, name, old, new, raw, data)


def command_line(rule):
    run = rule.get("run")
    return shlex.join(run) if isinstance(run, list) and all(isinstance(a, str) for a in run) else repr(run)


def describe(rule):
    tail = tr(" + аргументы из сессии", " + arguments from the session") if rule.get("args") is True else ""
    return tr(f"{command_line(rule)}{tail} в {rule.get('cwd')}", f"{command_line(rule)}{tail} in {rule.get('cwd')}")


def entry_code(name, rule):
    """Запись списка в виде JSON, как в commands.json."""
    lines = [f"  {json.dumps(key, ensure_ascii=False)}: {json.dumps(value, ensure_ascii=False)}"
             for key, value in rule.items()]
    return json.dumps(name, ensure_ascii=False) + ": {\n" + ",\n".join(lines) + "\n}"


def foreign_chars(entry):
    """Символы вне ASCII в записи: кириллическая "о" в пути выглядит как латинская, U+00A0 как пробел.
    -> список "о U+043E CYRILLIC SMALL LETTER O" без повторов, не больше шести."""
    import unicodedata
    seen = []
    for ch in json.dumps(entry, ensure_ascii=False):
        if ord(ch) > 0x7E and ch not in seen:
            seen.append(ch)
    out = [f"{ch if unicodedata.category(ch)[0] in 'LNPS' else ' '} U+{ord(ch):04X} {unicodedata.name(ch, '?')}"
           for ch in seen[:6]]
    return out + (["…"] if len(seen) > 6 else [])


def dialog(change):
    """Строки окна подтверждения на языке agentmeister."""
    name = change.name
    sandbox = tr("Команда пойдет вне песочницы, с прямой сетью.",
                 "The command runs outside the sandbox with direct network access.")
    if change.op == "remove":
        title = tr("удалить команду", "remove a command")
        heading = tr(f"Сессия просит удалить команду {name} из host-run",
                     f"A session wants to remove the host-run command {name}")
        text = tr("Если разрешишь, сессии через proxy больше не смогут ее запускать.",
                  "Once allowed, proxied sessions can no longer run it.")
        code = entry_code(name, change.old)
    elif change.old is not None:
        title = tr("заменить команду", "replace a command")
        heading = tr(f"Сессия просит заменить команду {name} в host-run",
                     f"A session wants to replace the host-run command {name}")
        text = sandbox + tr(" Если разрешишь, любая сессия через proxy будет запускать новый вариант.",
                            " Once allowed, any proxied session runs the new version.")
        code = (tr("// сейчас", "// now") + "\n" + entry_code(name, change.old) + "\n\n"
                + tr("// станет", "// becomes") + "\n" + entry_code(name, change.new))
    else:
        title = tr("добавить команду", "add a command")
        heading = tr("Сессия просит новую команду для host-run", "A session wants a new host-run command")
        text = sandbox + tr(" Если разрешишь, ее сможет запускать любая сессия через proxy.",
                            " Once allowed, any proxied session can run it.")
        code = entry_code(name, change.new)
    if change.op != "remove" and change.new.get("args") is True:
        text += tr(" Сессия сможет дописывать к ней свои аргументы.", " Sessions can append their own arguments to it.")
    foreign = foreign_chars({name: change.old if change.op == "remove" else change.new})
    if foreign:
        # русские имена папок законны, но так же выглядит и подмена латинской буквы похожей
        text += tr(" Внимание, в записи есть символы не из латиницы, они бывают похожи на латинские. Проверь путь "
                   "и команду: " + "; ".join(foreign) + ".",
                   " Heads up, the entry has non-Latin characters, which can look like Latin ones. Check the path "
                   "and the command: " + "; ".join(foreign) + ".")
    note = tr("Кнопка срабатывает только от клика мышью или трекпадом, агент ее не нажмет",
              "Only a real mouse or trackpad click works here, the agent can't press it")
    if phone_ready():
        note += tr(". Ответить можно и с телефона", ". You can also answer on the phone")
    return {
        "title": f"agentmeister host-run: {title}",
        "heading": heading,
        "context": tr(f"host-run · белый список {tilde(COMMANDS)}", f"host-run · allowlist {tilde(COMMANDS)}"),
        "text": text,
        "code": code,
        "note": note,
        "deny": tr("Отказать", "Deny"),
        "allow": tr("Разрешить", "Allow"),
        "covered": tr("Поверх лежит окно программы {app}. Убери его, и кнопка заработает.",
                      "A window of {app} is on top. Move it away and the button will work."),
        "expiry": tr("Без ответа через {left} считается отказом", "No answer in {left} counts as deny"),
    }


def phone_ready():
    """Удаленный доступ включен и телефон сопряжен: запрос уйдет и на него."""
    try:
        import remote_approve
        return remote_approve.phone_ready()
    except (OSError, ValueError, ImportError):
        return False


def dialog_args(change):
    """Аргументы окна подтверждения. {left} в --expiry окно меняет на обратный отсчет, {app} в --covered на имя
    программы, чье окно лежит сверху."""
    args = []
    for key, value in dialog(change).items():
        args += [f"--{key}", value]
    return args + ["--timeout", str(CONFIRM_TIMEOUT)]


def write_list(path, data):
    """Записать список целиком через временный файл и rename в той же проверенной папке."""
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    try:
        fd = trusted_dir(path)
    except OSError as e:
        raise RuleError(tr(f"не записал {tilde(path)}: {e}", f"couldn't write {tilde(path)}: {e}"))
    tmp = f".{os.path.basename(path)}.{os.getpid()}.{threading.get_ident()}.tmp"
    try:
        text = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
        file_fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
        try:
            os.fchmod(file_fd, 0o600)
            os.write(file_fd, text.encode())
            os.fsync(file_fd)
        finally:
            os.close(file_fd)
        os.rename(tmp, os.path.basename(path), src_dir_fd=fd, dst_dir_fd=fd)
        os.fsync(fd)
    except OSError as e:
        try:
            os.unlink(tmp, dir_fd=fd)
        except OSError:
            pass
        raise RuleError(tr(f"не записал {tilde(path)}: {e}", f"couldn't write {tilde(path)}: {e}"))
    finally:
        os.close(fd)


def apply_change(change, path):
    """Записать изменение, если список не поменяли, пока было открыто окно."""
    raw, _ = read_list(path)
    if raw != change.raw:
        raise RuleError(tr("список поменялся, пока было открыто окно, попроси еще раз",
                           "the list changed while the window was open, ask again"))
    write_list(path, change.data)


PINNED_CONFIRM = None  # исходник окна, прочитанный при старте исполнителя
SERVING = False  # это процесс исполнителя: без запомненного исходника окно не собирается


def pin_confirm():
    """Запомнить исходник окна при старте. Сессия может писать в репозиторий, и если бы исполнитель собирал окно
    из файла на диске при каждом запросе, она подменила бы его окном, которое само отвечает "Разрешить"."""
    global PINNED_CONFIRM
    try:
        with open(CONFIRM_SRC, "rb") as f:
            PINNED_CONFIRM = f.read()
    except OSError:
        PINNED_CONFIRM = None


def confirm_helper():
    """Собранное окно подтверждения. Исходник, запомненный при старте, копируется в папку состояния и собирается
    там же. Правка файла на диске до перезапуска исполнителя на окно не влияет."""
    source = PINNED_CONFIRM
    if source is None and SERVING:
        # исходника не было при старте: с диска его не берем, сессия могла его подложить
        raise RuleError(tr("исходник окна подтверждения не прочитался при старте исполнителя, перезапусти его",
                           "the confirm window source wasn't read when the runner started, restart it"))
    if source is None:
        try:
            with open(CONFIRM_SRC, "rb") as f:
                source = f.read()
        except OSError as e:
            raise RuleError(tr(f"нет исходника окна подтверждения: {e}", f"no confirm window source: {e}"))
    digest = hashlib.sha256(source).hexdigest()[:16]
    binary = os.path.join(CONFIRM_DIR, f"agentmeister-confirm-{digest}")
    if os.access(binary, os.X_OK):
        return binary
    if not shutil.which("swiftc"):
        raise RuleError(tr("для окна подтверждения нужен swiftc: xcode-select --install",
                           "the confirm window needs swiftc: xcode-select --install"))
    os.makedirs(CONFIRM_DIR, mode=0o700, exist_ok=True)
    src = os.path.join(CONFIRM_DIR, f"main-{digest}.{os.getpid()}.swift")
    out = binary + f".{os.getpid()}.tmp"
    try:
        with open(src, "wb") as f:
            f.write(source)
        r = subprocess.run(["swiftc", "-O", "-swift-version", "5", src, "-o", out], capture_output=True, text=True,
                           timeout=600, env=command_env())
        if r.returncode != 0:
            raise RuleError(tr("не собрал окно подтверждения: ", "couldn't build the confirm window: ") + r.stderr[-500:])
        os.replace(out, binary)
    except (OSError, subprocess.SubprocessError) as e:
        raise RuleError(tr(f"не собрал окно подтверждения: {e}", f"couldn't build the confirm window: {e}"))
    finally:
        for leftover in (src, out):
            try:
                os.remove(leftover)
            except OSError:
                pass
    for name in os.listdir(CONFIRM_DIR):
        if name.startswith("agentmeister-confirm-") and name != os.path.basename(binary):
            try:
                os.remove(os.path.join(CONFIRM_DIR, name))
            except OSError:
                pass
    return binary


def answer_text(answer):
    minutes = CONFIRM_TIMEOUT // 60
    return {"deny": tr("отказ в окне", "denied in the window"), "closed": tr("окно закрыли", "the window was closed"),
            "timeout": tr(f"нет ответа за {minutes} мин", f"no answer in {minutes} min"),
            "gone": tr("сессия перестала ждать", "the session stopped waiting"),
            "phone-deny": tr("отказ на телефоне", "denied on the phone")}.get(answer, answer)


def phone_request(change):
    """Положить запрос для телефона, если мост в приложении включен и телефон сопряжен: (rid, hash) или None.
    Хеш считается по тому же тексту, что увидит телефон; ответ без этого хеша не принимается."""
    try:
        if not phone_ready():
            return None
        import remote_approve as ra
        import secrets
        d = dialog(change)
        rid = secrets.token_hex(8)
        tool, text, note, warning, project = "host-run", d["code"], d["text"], "", "host-run"
        req = {"rid": rid, "sid": "", "tool": tool, "text": text, "note": note, "cut": False, "warning": warning,
               "project": project, "title": d["heading"], "agent": "host-run", "at": time.time()}
        os.makedirs(PHONE_DIR, mode=0o755, exist_ok=True)
        tmp = os.path.join(PHONE_DIR, f".{rid}.tmp")
        with open(tmp, "w") as f:
            json.dump(req, f, ensure_ascii=False)
        os.replace(tmp, os.path.join(PHONE_DIR, f"{rid}.json"))
        return rid, ra.digest(rid, "", tool, text, note, warning, project)
    except (OSError, ValueError, ImportError) as e:
        log(f"phone request {change.name}: {e}")
        return None


def phone_answer(asked):
    """Ответ телефона на этот запрос: allow, deny или None, пока его нет."""
    import remote_approve as ra
    got = ra.answer(asked[0], asked[1])
    return got["decision"] if got else None


def phone_done(asked):
    """Запрос больше не ждет: приложение уберет его с телефона. Ответ тоже стираем, он одноразовый."""
    import remote_approve as ra
    for path in (os.path.join(PHONE_DIR, f"{asked[0]}.json"), os.path.join(ra.ANSWERS_DIR, f"{asked[0]}.json")):
        try:
            os.remove(path)
        except OSError:
            pass


def ask_human(conn, change):
    """Показать окно (и запрос на телефоне) и дождаться ответа: allow, deny, closed, timeout или gone, если клиент
    отключился. Первый ответ решает: ответили с телефона, окно закрывается."""
    try:
        child = subprocess.Popen([confirm_helper(), *dialog_args(change)],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 start_new_session=True, env=command_env())
    except OSError as e:
        raise RuleError(tr(f"окно подтверждения не открылось: {e}", f"the confirm window didn't open: {e}"))
    gone = threading.Event()

    def watch_client():
        try:
            while conn.recv(4096):
                pass
        except OSError:
            pass
        if child.poll() is None:
            gone.set()
            child.terminate()

    threading.Thread(target=watch_client, daemon=True).start()
    asked = phone_request(change)
    phone = None
    deadline = time.monotonic() + CONFIRM_TIMEOUT + 30
    try:
        while True:
            try:
                out, err = child.communicate(timeout=0.5 if asked else max(1, deadline - time.monotonic()))
                break
            except subprocess.TimeoutExpired:
                if asked and (phone := phone_answer(asked)):
                    # окно в своей группе процессов (start_new_session): закрываем ее целиком
                    try:
                        os.killpg(child.pid, signal.SIGTERM)
                    except OSError:
                        child.terminate()
                    out, err = child.communicate()
                    break
                if time.monotonic() > deadline:
                    child.kill()
                    out, err = child.communicate()
                    break
    finally:
        if asked:
            phone_done(asked)
    for line in err.decode(errors="replace").splitlines():
        log(f"confirm {change.name}: {line}")
    if phone:
        log(f"confirm {change.name}: {phone} on the phone")
        return phone if phone == "allow" else "phone-deny"
    if gone.is_set():
        return "gone"
    answer = out.decode(errors="replace").strip()
    return answer if answer in ("allow", "deny", "closed", "timeout") else "closed"



def drain(stream):
    """Дочитать вывод до конца и закрыть."""
    with stream:
        try:
            while os.read(stream.fileno(), 65536):
                pass
        except OSError:
            pass


def peer_pid(conn):
    """pid клиента на том конце unix-сокета, 0, если ядро не сказало."""
    try:
        return struct.unpack("i", conn.getsockopt(0, 2, 4))[0]  # SOL_LOCAL, LOCAL_PEERPID
    except (OSError, struct.error):
        return 0


def sandboxed(pid):
    """В песочнице ли процесс. Не узнали: считаем, что да."""
    try:
        import ctypes
        return ctypes.CDLL("/usr/lib/libSystem.B.dylib").sandbox_check(ctypes.c_int(pid), None, ctypes.c_int(0)) != 0
    except (OSError, AttributeError):
        return True


def client_launch(pid):
    """Кто просит открыть сессию: (запись лаунчера о его сессии, точно ли он не в песочнице). Переменным клиента
    верить нельзя: строгая сессия могла назвать себя обычной. Лаунчер ищем среди родителей клиента по записям
    держателей mihomo, а запись о вкладке он оставил до песочницы. Клиент, который отвязался от родителей, остается
    без записи, и новая сессия будет строгой."""
    if pid > 0 and not sandboxed(pid):
        return None, True
    import restart_job
    from claude_proc import ps
    for _ in range(40):
        if pid <= 1:
            break
        if os.path.exists(os.path.join(restart_job.PROXY_STATE, "holders", str(pid))):
            tty = ps("tty", pid)
            return (restart_job.launch_record(tty) if tty and "?" not in tty else None), False
        parent = ps("ppid", pid)
        pid = int(parent) if parent.isdigit() else 0
    return None, False


class Server:
    def __init__(self, sock_path=SOCK, commands=None):
        self.sock_path = sock_path
        self.commands = commands or COMMANDS
        self.jobs = 0
        self.running = {}  # id запуска -> (имя, остановить)
        self.lock = threading.Lock()
        self.edit = threading.Lock()  # одно окно и одна правка списка за раз

    def handle(self, conn):
        with conn:
            line = b""
            while not line.endswith(b"\n"):
                chunk = conn.recv(4096)
                if not chunk or len(line) > MAX_REQUEST:
                    return
                line += chunk
            try:
                request = json.loads(line)
                if not isinstance(request, dict):
                    raise ValueError(tr("ожидался объект", "expected an object"))
            except ValueError as e:
                send_frame(conn, b"e", tr(f"плохой запрос: {e}", f"bad request: {e}").encode())
                send_frame(conn, b"x", b"2")
                return
            if request.get("op") == "ping":
                send_frame(conn, b"v", json.dumps({"version": version(), "pid": os.getpid(), "jobs": self.jobs,
                                                   "code": CODE, "ops": list(OPS)}).encode())
                return
            if request.get("op") == "open":
                self.open(conn, request)
                return
            if request.get("op") == "app":
                self.app(conn, request)
                return
            if request.get("op") in EDITS:
                self.change(conn, request)
                return
            if request.get("op") == "cancel":
                self.cancel(conn, request)
                return
            try:
                name, args = request.get("name"), request.get("args") or []
                if not isinstance(name, str) or not isinstance(args, list):
                    raise RuleError(tr("нужны name и args", "name and args are required"))
                argv, cwd = resolve(name, args, load(self.commands))
            except RuleError as e:
                send_frame(conn, b"e", str(e).encode())
                send_frame(conn, b"x", b"2")
                return
            self.run(conn, name, argv, cwd, request.get("tab"))

    def change(self, conn, request):
        removing = request.get("op") == "remove"
        verb = tr("удалена", "removed") if removing else tr("добавлена", "added")
        with self.edit:
            try:
                change = plan_change(request, self.commands)
                if change.op == "same":
                    send_frame(conn, b"o", tr(f"{change.name} уже есть в списке в том же виде\n",
                                               f"{change.name} is already in the list as is\n").encode())
                    send_frame(conn, b"x", b"0")
                    return
                answer = ask_human(conn, change)
                log(f"{change.op} {change.name}: {answer}")
                if answer != "allow":
                    send_frame(conn, b"e", tr(f"{change.name} не {verb}: {answer_text(answer)}",
                                               f"{change.name} not {verb}: {answer_text(answer)}").encode())
                    send_frame(conn, b"x", b"1")
                    return
                apply_change(change, self.commands)
            except RuleError as e:
                send_frame(conn, b"e", tr(f"не {verb}: {e}", f"not {verb}: {e}").encode())
                send_frame(conn, b"x", b"2")
                return
            except OSError:
                return  # клиент отключился
        if change.op == "remove":
            text = tr(f"команда {change.name} удалена из списка\n", f"command {change.name} removed from the list\n")
        elif change.old:
            text = tr(f"команда {change.name} заменена: {describe(change.new)}\n",
                      f"command {change.name} replaced: {describe(change.new)}\n")
        else:
            text = tr(f"команда {change.name} добавлена: {describe(change.new)}\n",
                      f"command {change.name} added: {describe(change.new)}\n")
        try:
            send_frame(conn, b"o", text.encode())
            send_frame(conn, b"x", b"0")
        except OSError:
            pass

    def open(self, conn, request):
        """Вкладка iTerm2 с новой сессией через proxy: из песочницы iTerm2 Apple Events не принимает."""
        import claude_open
        argv = request.get("argv")
        try:
            if not (isinstance(argv, list) and all(isinstance(a, str) for a in argv)):
                raise ValueError(tr("нужен список аргументов", "a list of arguments is required"))
            cmd = claude_open.host_open_command(argv, *client_launch(peer_pid(conn)))
        except ValueError as e:
            send_frame(conn, b"e", str(e).encode())
            send_frame(conn, b"x", b"2")
            return
        log(f"open {cmd[2]}")
        try:
            text, failed = claude_open.open_tab(cmd)
        except Exception as e:  # noqa: BLE001 — сессия должна получить ответ, а не оборванное соединение
            text, failed = tr(f"вкладка не открылась: {e}", f"the tab didn't open: {e}"), True
        log(f"open {cmd[2]}: {'failed' if failed else 'ok'}")
        try:
            send_frame(conn, b"o" if not failed else b"e", text.encode() + (b"\n" if not failed else b""))
            send_frame(conn, b"x", b"1" if failed else b"0")
        except OSError:
            pass

    def app(self, conn, request):
        """Вкладка в приложении Agentmeister по просьбе сессии: ее запрос с тем, кто она на самом деле. Код 3: приложение
        запрос не взяло."""
        asked, wait = request.get("request"), request.get("wait")
        try:
            if not isinstance(asked, dict):
                raise ValueError(tr("нужен request", "request is required"))
            wait = min(APP_ANSWER_MAX, max(0, float(wait or 0)))
        except (TypeError, ValueError) as e:
            send_frame(conn, b"e", str(e).encode())
            send_frame(conn, b"x", b"2")
            return
        pid = peer_pid(conn)
        with self.lock:
            self.jobs += 1  # человек может отвечать минуты: ensure() новой версии не остановит нас посреди вопроса
        try:
            answer = put_app_request(asked, wait, pid, *client_launch(pid))
        finally:
            with self.lock:
                self.jobs -= 1
        log(f"app: {'not taken' if answer is None else 'ok' if answer.get('ok') else 'refused'}")
        try:
            if answer is not None:
                send_frame(conn, b"o", json.dumps(answer).encode())
            send_frame(conn, b"x", b"3" if answer is None else b"0")
        except OSError:
            pass

    def cancel(self, conn, request):
        """Остановить идущую команду, кто бы ее ни запустил: просит человек из окна или обычного терминала. Сессия из
        песочницы чужую команду не остановит, а свою прерывает Ctrl+C."""
        if sandboxed(peer_pid(conn)):
            send_frame(conn, b"e", tr("из сессии через proxy можно остановить только свою команду, через Ctrl+C",
                                      "a proxied session can stop only its own command, with Ctrl+C").encode())
            send_frame(conn, b"x", b"2")
            return
        which = request.get("run")
        with self.lock:
            found = [job for run_id, job in self.running.items() if which in (run_id, job[0])]
        if not found:
            send_frame(conn, b"e", tr(f"{which} сейчас не идет", f"{which} isn't running").encode())
            send_frame(conn, b"x", b"1")
            return
        for name, halt in found:
            log(f"stop {name}: asked")
            threading.Thread(target=halt, daemon=True).start()
            send_frame(conn, b"o", tr(f"{name} остановлена\n", f"{name} stopped\n").encode())
        send_frame(conn, b"x", b"0")

    def run(self, conn, name, argv, cwd, tab=None):
        session = sandboxed(peer_pid(conn))

        def record(pid):
            return host_runs.Record(name, argv, cwd, pid, tab, session)

        host_runs.sweep()
        try:
            child = subprocess.Popen(argv, cwd=cwd, env=command_env(), stdin=subprocess.DEVNULL,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
        except OSError as e:
            text = tr(f"не запустил {argv[0]}: {e}", f"couldn't start {argv[0]}: {e}").encode()
            kept = record(0)
            kept.add(text + b"\n")
            kept.end(127)
            send_frame(conn, b"e", text)
            send_frame(conn, b"x", b"127")
            return
        kept = record(child.pid)
        stopped = threading.Event()
        code = None
        def stop_child():
            if child.poll() is None:
                stopped.set()
                try:
                    os.killpg(child.pid, signal.SIGTERM)
                except OSError:
                    return
                try:
                    child.wait(10)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except OSError:
                        pass

        with self.lock:
            self.jobs += 1
            self.running[kept.id] = (name, stop_child)
        log(f"start {name} pid {child.pid}: {' '.join(argv)}")

        def watch_client():
            # Клиент больше ничего не пишет: EOF значит, что его прервали, и команду надо остановить.
            try:
                while conn.recv(4096):
                    pass
            except OSError:
                pass
            if child.poll() is None:
                log(f"client gone, stop {name} pid {child.pid}")
                stop_child()

        threading.Thread(target=watch_client, daemon=True).start()
        alive = True
        ended = None
        try:
            while True:
                # команда вышла, а ее фоновый процесс держит вывод открытым: ответ не ждет, пока он закончится
                ready = select.select([child.stdout], [], [], 0.5)[0]
                if child.poll() is not None:
                    ended = ended or time.monotonic()
                    if not ready or time.monotonic() - ended > 5:
                        break
                if not ready:
                    continue
                chunk = os.read(child.stdout.fileno(), 65536)
                if not chunk:
                    break
                kept.add(chunk)
                if alive:
                    try:
                        send_frame(conn, b"o", chunk)
                    except OSError:
                        alive = False
                        stop_child()
            code = child.wait()
            code = code if code >= 0 else 128 - code
            kept.end(code, stopped.is_set())
            log(f"end {name} pid {child.pid}: exit {code}")
            if alive:
                send_frame(conn, b"x", str(code).encode())
        except OSError:
            stop_child()
        finally:
            # закрыть трубу сразу нельзя: оставшийся процесс упал бы на следующей строке вывода
            threading.Thread(target=drain, args=(child.stdout,), daemon=True).start()
            if code is None:
                kept.end(None, stopped.is_set())
            with self.lock:
                self.jobs -= 1
                self.running.pop(kept.id, None)

    def serve_forever(self, listener):
        while True:
            try:
                conn, _ = listener.accept()
            except OSError:
                if listener.fileno() < 0:
                    return  # сокет закрыли: выходим без трейсбека
                if sys.exc_info()[0] is ConnectionAbortedError:
                    continue  # клиент оборвал соединение до accept
                raise
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()


def listen(path):
    try:
        os.remove(path)
    except FileNotFoundError:
        pass
    listener = socket.socket(socket.AF_UNIX)
    old = os.umask(0o177)
    try:
        listener.bind(path)
    finally:
        os.umask(old)
    listener.listen(8)
    return listener


def lock(f, wait=2.0):
    """flock на pid-файл. Старый исполнитель может еще выходить, поэтому ждем его немного."""
    deadline = time.monotonic() + wait
    while True:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except OSError:
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.1)


def remove_own_socket(path, inode):
    """Убрать сокет при выходе, только если он все еще наш: новый исполнитель мог уже открыть свой."""
    try:
        if os.lstat(path).st_ino == inode:
            os.remove(path)
    except OSError:
        pass


def wait_gone(pid, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.05)
    return False


def stop_old(pid):
    """Остановить исполнитель старой версии и дождаться выхода, чтобы новый не столкнулся с ним."""
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return
    if wait_gone(pid, 3):
        return
    log(f"old runner pid {pid} ignores SIGTERM, SIGKILL")
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        return
    wait_gone(pid, 1)


def serve():
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    os.chmod(STATE, 0o700)
    pid = open(PIDFILE, "a+")
    if not lock(pid):
        return 0  # уже работает другой
    if not nested_sandbox_ok():
        log("refuse: running inside a sandbox")
        print(tr("agentmeister host-run: исполнитель запущен внутри песочницы, вне ее запусти agentmeister host-run serve",
                 "agentmeister host-run: the runner was started inside a sandbox, run agentmeister host-run serve "
                 "outside it"), file=sys.stderr)
        return 1
    pid.seek(0)
    pid.truncate()
    pid.write(str(os.getpid()))
    pid.flush()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    global SERVING
    SERVING = True
    pin_confirm()
    log(f"serve {version()} pid {os.getpid()}")
    host_runs.adopt()
    threading.Thread(target=host_runs.keep_sweeping, daemon=True).start()
    listener = listen(SOCK)
    mine = os.stat(SOCK).st_ino
    try:
        os.remove(STARTING)
    except OSError:
        pass
    try:
        Server().serve_forever(listener)
    finally:
        remove_own_socket(SOCK, mine)
    return 0


def ping(path=SOCK, timeout=2):
    try:
        with socket.socket(socket.AF_UNIX) as conn:
            conn.settimeout(timeout)
            conn.connect(path)
            conn.sendall(b'{"op": "ping"}\n')
            kind, payload = recv_frame(conn)
            return json.loads(payload) if kind == b"v" else None
    except (OSError, ValueError):
        return None


def ensure():
    """Поднять исполнитель из лаунчера сессии, пока песочницы еще нет. Он нужен и без списка команд: первую
    команду добавляет host-run add, а его обслуживает исполнитель."""
    info = ping()
    if info and info.get("version") == version() and info.get("code") == CODE:
        return
    if info and info.get("jobs"):
        return  # старая версия занята командой, обновится в следующий раз
    if info and isinstance(info.get("pid"), int) and info["pid"] > 1:
        stop_old(info["pid"])
    proc = subprocess.Popen([sys.executable, os.path.abspath(__file__), "serve"], stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, cwd="/",
                            env=command_env())
    try:
        os.makedirs(STATE, mode=0o700, exist_ok=True)
        with open(STARTING, "w") as f:
            json.dump({"pid": proc.pid, "at": time.time()}, f)
    except OSError:
        pass


def starting():
    """Исполнитель запускается: ensure() его поднял недавно, процесс жив, а сокет еще не слушает."""
    try:
        with open(STARTING) as f:
            data = json.load(f)
        pid, at = int(data["pid"]), float(data["at"])
    except (OSError, ValueError, KeyError, TypeError):
        return False
    if time.time() - at > STARTING_FOR:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


def not_running():
    return tr("agentmeister host-run: исполнитель не запущен. Он стартует с новой сессией через proxy, "
              "или в обычном терминале запусти (agentmeister host-run serve &)",
              "agentmeister host-run: the runner isn't running. It starts with a new proxied session, "
              "or run (agentmeister host-run serve &) in a regular terminal")


def call(name, args, path=SOCK, out=None, err=None):
    request = {"name": name, "args": args}
    if os.environ.get("AGENTMEISTER_TAB"):
        request["tab"] = os.environ["AGENTMEISTER_TAB"]  # окно покажет, какая вкладка запустила команду
    return exchange(request, path, out, err)


def exchange(request, path=SOCK, out=None, err=None):
    out = out or sys.stdout.buffer
    err = err or sys.stderr
    conn = socket.socket(socket.AF_UNIX)
    try:
        conn.connect(path)
    except OSError:
        conn.close()
        print(not_running(), file=err)
        return 125
    with conn:
        conn.sendall(json.dumps(request).encode() + b"\n")
        while True:
            kind, payload = recv_frame(conn)
            if kind is None:
                print(tr("agentmeister host-run: исполнитель оборвал соединение", "agentmeister host-run: the runner dropped the connection"),
                      file=err)
                return 125
            if kind == b"o":
                out.write(payload)
                out.flush()
            elif kind == b"e":
                print(f"agentmeister host-run: {payload.decode(errors='replace')}", file=err)
            elif kind == b"x":
                return int(payload)


def put_app_request(request, wait, pid, record, vouched):
    """Запрос приложению в закрытую папку. asker: процесс, который просит, и строгая ли его сессия; то, что написала о
    себе она сама, не берем."""
    import claude_open
    import launch_policy
    plan = launch_policy.decide({"proxy": True, "strict": False, "flags": []}, record, vouched, opening=True)
    try:
        os.makedirs(STATE, mode=0o700, exist_ok=True)
        os.makedirs(APP_OPEN, mode=0o700, exist_ok=True)
    except OSError:
        return None
    return claude_open.ask_app(dict(request, asker={"pid": pid, "strict": plan.strict}), wait, folder=APP_OPEN)


def ask_app(request, wait=0.0, path=SOCK):
    """Просьба сессии открыть вкладку в приложении. -> (взялся ли за нее исполнитель, ответ приложения или None).
    Вне песочницы исполнитель не нужен: закрытая папка открыта и нам."""
    if not sandboxed(os.getpid()):
        return True, put_app_request(request, wait, os.getpid(), None, True)
    out = io.BytesIO()
    try:
        code = exchange({"op": "app", "request": request, "wait": wait}, path, out, io.StringIO())
        if code == 3:
            return True, None
        # 2 отвечает исполнитель прежней версии, 125 значит, что его нет или он закрыт для этой сессии (Codex, Ori)
        answer = json.loads(out.getvalue()) if code == 0 else None
    except (OSError, ValueError):
        return False, None
    return isinstance(answer, dict), answer if isinstance(answer, dict) else None


def add_usage():
    return tr("agentmeister host-run add <имя> --cwd <папка> --run <программа> [аргументы...] [--args] [--replace]",
              "agentmeister host-run add <name> --cwd <folder> --run <program> [arguments...] [--args] [--replace]")


def parse_add(argv):
    """Запрос add из аргументов. Флаги --args и --replace можно ставить до --run и в самом конце."""
    if not argv or argv[0].startswith("-"):
        raise RuleError(tr("нужно имя: ", "a name is required: ") + add_usage())
    entry = {"name": argv[0], "cwd": None, "run": None, "args": False}
    replace = False
    rest, i = argv[1:], 0
    while i < len(rest):
        arg = rest[i]
        if arg == "--cwd" and i + 1 < len(rest):
            entry["cwd"], i = rest[i + 1], i + 2
            continue
        if arg.startswith("--cwd="):
            entry["cwd"] = arg.split("=", 1)[1]
        elif arg == "--args":
            entry["args"] = True
        elif arg == "--replace":
            replace = True
        elif arg == "--run":
            run = rest[i + 1:]
            while run and run[-1] in ("--args", "--replace"):
                if run.pop() == "--args":
                    entry["args"] = True
                else:
                    replace = True
            entry["run"] = run
            break
        else:
            raise RuleError(tr(f"не знаю {arg}: ", f"unknown {arg}: ") + add_usage())
        i += 1
    if not entry["cwd"]:
        raise RuleError(tr("нужна папка --cwd: ", "--cwd is required: ") + add_usage())
    if not entry["run"]:
        raise RuleError(tr("нужна команда после --run: ", "a command is required after --run: ") + add_usage())
    entry["cwd"] = os.path.abspath(os.path.expanduser(entry["cwd"]))
    return {"op": "add", "command": entry, "replace": replace}


def parse_remove(argv):
    if len(argv) != 1 or argv[0].startswith("-"):
        raise RuleError(tr("agentmeister host-run remove <имя>", "agentmeister host-run remove <name>"))
    return {"op": "remove", "command": {"name": argv[0]}}


def send_op(request, path=SOCK, out=None, err=None):
    """Отправить add, remove, open или cancel. Старый исполнитель их не знает, его надо перезапустить: тогда 125."""
    err = err or sys.stderr
    info = ping(path)
    if info is None:
        print(not_running(), file=err)
        return 125
    if request["op"] not in (info.get("ops") or []):
        print(tr(f"agentmeister host-run: исполнитель {info.get('version')} не умеет {request['op']}. Он обновится "
                 "с новой сессией через proxy, или в обычном терминале выполни "
                 "agentmeister host-run stop; (agentmeister host-run serve &)",
                 f"agentmeister host-run: runner {info.get('version')} doesn't support {request['op']}. It updates "
                 "with a new proxied session, or run agentmeister host-run stop; (agentmeister host-run serve &) "
                 "in a regular terminal"), file=err)
        return 125
    if request["op"] in EDITS:
        minutes = CONFIRM_TIMEOUT // 60
        print(tr(f"agentmeister host-run: жду подтверждения в окне на маке (до {minutes} мин)",
                 f"agentmeister host-run: waiting for confirmation in the window on the Mac (up to {minutes} min)"),
              file=err)
    return exchange(request, path, out, err)


def open_usage():
    return tr("""agentmeister host-run open <проект> [-k | -n] [-i] [--proxy=<подписка>] -- [аргументы claude]

Открыть вкладку в текущем окне iTerm2 и запустить в ней agentmeister open <проект> -k -x --new -- [аргументы].
Вкладку открывает исполнитель вне песочницы. Сессия идет через proxy, флаг -d не принимается.
Из сессии только через одну подписку новая идет через нее же, --proxy=<подписка> выбирает другую.
Флаги claude, ослабляющие защиту (права, настройки, MCP, плагины), из сессии не проходят.""",
              """agentmeister host-run open <project> [-k | -n] [-i] [--proxy=<subscription>] -- [claude arguments]

Open a tab in the current iTerm2 window and run agentmeister open <project> -k -x --new -- [arguments] in it.
The runner outside the sandbox opens the tab. The session goes through the proxy, -d is not accepted.
From a session tied to one subscription the new one uses it too, --proxy=<subscription> picks another.
Claude flags that loosen protection (permissions, settings, MCP, plugins) don't pass from a session.""")


def show_list():
    try:
        rules = load()
    except RuleError as e:
        print(f"{BAD} {e}")
        return 1
    if not rules:
        print(f"{WARN} " + tr(f"список пуст. Добавь команду через agentmeister host-run add или создай {tilde(COMMANDS)} "
                              f"в обычном терминале, например\n{EXAMPLE}",
                              f"the list is empty. Add a command with agentmeister host-run add or create "
                              f"{tilde(COMMANDS)} in a regular terminal, for example\n{EXAMPLE}"))
        return 0
    for name, rule in sorted(rules.items()):
        tail = tr(" [аргументы]", " [arguments]") if rule["args"] else ""
        print(f"  {name:<20} {' '.join(rule['run'])}{tail}  " + paint(tr("в ", "in ") + tilde(rule["cwd"]), "2"))
    return 0


def status():
    info = ping()
    if info:
        print(f"{OK} " + tr(f"исполнитель работает (pid {info.get('pid')}, версия {info.get('version')}, "
                            f"команд идет {info.get('jobs')})",
                            f"the runner is up (pid {info.get('pid')}, version {info.get('version')}, "
                            f"{info.get('jobs')} running)"))
    else:
        print(f"{WARN} " + tr("исполнитель не запущен", "the runner isn't running"))
    return show_list()


def stop(argv=()):
    if argv:
        return send_op({"op": "cancel", "run": argv[0]})
    info = ping()
    if not info:
        print(f"{OK} " + tr("исполнитель не запущен", "the runner isn't running"))
        return 0
    os.kill(info["pid"], signal.SIGTERM)
    print(f"{OK} " + tr("исполнитель остановлен", "the runner stopped"))
    return 0


def usage():
    return tr(f"""agentmeister host-run <имя> [аргументы]   выполнить команду из белого списка вне песочницы сессии
agentmeister host-run add <имя> --cwd <папка> --run <программа> [аргументы...] [--args] [--replace]
                                            попросить добавить команду в список
agentmeister host-run remove <имя>          попросить удалить команду из списка
agentmeister host-run open <проект> [флаги agentmeister open] -- [аргументы claude]
                                            новая сессия во вкладке iTerm2, через proxy
agentmeister host-run list                  команды из списка
agentmeister host-run status                работает ли исполнитель
agentmeister host-run log [имя]             последние запуски или вывод последнего запуска команды
agentmeister host-run serve                 запустить исполнитель (в обычном терминале)
agentmeister host-run stop [имя]            остановить исполнитель, а с именем только эту команду

Сессия через proxy работает в песочнице macOS. Команда из списка выполняется вне ее, как в обычном
терминале, и ходит в сеть напрямую. Вывод и код выхода возвращаются в сессию, Ctrl+C останавливает
команду. Список лежит в {tilde(COMMANDS)}, из песочницы писать в него нельзя.

Вывод последних запусков хранится три дня, по пять на команду, у каждого до мегабайта с конца. В нем бывают
секреты, поэтому log и stop <имя> работают в обычном терминале и в окне Agentmeister, а из сессии через proxy нет.

add и remove меняют список через исполнитель. Он показывает на маке окно с именем, папкой и командой,
и запись меняется, только если нажать "Разрешить" мышью или трекпадом. Клавиатурой, из сессии или
через Универсальный доступ кнопку не нажать. Если включен удаленный доступ и подключен телефон, тот же
запрос приходит и на него, и решает первый ответ. Отказ, закрытое окно и {CONFIRM_TIMEOUT // 60} минуты без ответа
дают код 1, ошибка в запросе или занятое имя код 2. --args разрешает сессии дописывать аргументы
в конец команды, --replace заменяет команду с тем же именем, и тогда в окне видно старую и новую.
Остальные записи файла сохраняются. Пример:
  agentmeister host-run add myapp-beta --cwd ~/Developer/myapp --run bundle exec fastlane ios_beta

open открывает вкладку в текущем окне iTerm2 и запускает там agentmeister open <проект> -k -x --new
с аргументами claude после --. Из песочницы iTerm2 вкладку не откроет, поэтому это делает исполнитель.
Сессия всегда идет через proxy, -d не принимается. Из сессии через proxy проходят только флаги claude, которые
защиту не ослабляют (--model, --effort, --permission-mode кроме bypassPermissions, --resume и другие), а строгая
сессия открывает строгую. Пример:
  agentmeister host-run open myapp -- --remote-control myapp "первый запрос"

Файл можно вести и руками в обычном терминале:
{EXAMPLE}
"args": true разрешает дописывать аргументы в конец команды.""",
              f"""agentmeister host-run <name> [arguments]  run an allowlisted command outside the session sandbox
agentmeister host-run add <name> --cwd <folder> --run <program> [arguments...] [--args] [--replace]
                                            ask to add a command to the list
agentmeister host-run remove <name>         ask to remove a command from the list
agentmeister host-run open <project> [agentmeister open flags] -- [claude arguments]
                                            new session in an iTerm2 tab, through the proxy
agentmeister host-run list                  commands in the list
agentmeister host-run status                whether the runner is up
agentmeister host-run log [name]            recent runs, or the output of the command's last run
agentmeister host-run serve                 start the runner (in a regular terminal)
agentmeister host-run stop [name]           stop the runner, or with a name only that command

A proxied session runs in a macOS sandbox. A command from the list runs outside it, as in a regular
terminal, with direct network access. Output and the exit code come back to the session, Ctrl+C stops
the command. The list is {tilde(COMMANDS)}, the sandbox can't write to it.

The output of recent runs is kept for three days, five runs per command, up to the last megabyte of each. It may hold
secrets, so log and stop <name> work in a regular terminal and in the Agentmeister window, not in a proxied session.

add and remove change the list through the runner. It shows a window on the Mac with the name, folder and
command, and the entry changes only if you click "Allow" with a mouse or trackpad. The keyboard, the session
and Accessibility can't press the button. If remote access is on and a phone is connected, the same request
goes to the phone too, and the first answer decides. Deny, a closed window and {CONFIRM_TIMEOUT // 60} minutes without an
answer give exit code 1, a bad request or a taken name exit code 2. --args lets sessions append arguments to the
command, --replace replaces the command with the same name, and the window then shows the old and new one.
Other entries in the file are kept. Example:
  agentmeister host-run add myapp-beta --cwd ~/Developer/myapp --run bundle exec fastlane ios_beta

open opens a tab in the current iTerm2 window and runs agentmeister open <project> -k -x --new there
with the claude arguments after --. iTerm2 won't open a tab from the sandbox, so the runner does it.
The session always goes through the proxy, -d is not accepted. From a proxied session only claude flags that
don't loosen protection pass (--model, --effort, --permission-mode except bypassPermissions, --resume, ...), and a
strict session opens a strict one. Example:
  agentmeister host-run open myapp -- --remote-control myapp "first prompt"

You can also edit the file by hand in a regular terminal:
{EXAMPLE}
"args": true lets sessions append arguments to the command.""")


def with_session_proxy(argv):
    """Сессия только через одну подписку открывает новую через нее же: --proxy=<имя> перед --, если маршрут
    не задан. Каскадная сессия ничего не добавляет, и новая тоже идет по очереди. Строгая открывает строгую."""
    cut = argv.index("--") if "--" in argv else len(argv)
    inside = bool(os.environ.get("MNRH_PROXY"))
    if inside and os.environ.get("MNRH_PROXY_STRICT") == "1" and "--strict" not in argv[:cut]:
        argv = argv[:cut] + ["--strict"] + argv[cut:]
        cut += 1
    sub = os.environ.get("MNRH_PROXY_SUB", "") if inside else ""
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,19}", sub) or any(a.startswith("--proxy=") for a in argv[:cut]):
        return argv
    return argv[:cut] + [f"--proxy={sub}"] + argv[cut:]


def own_log():
    """В списке, который завели до host-run log, могла быть своя команда log: она и запускается."""
    try:
        return "log" in load()
    except RuleError:
        return False


def main(argv):
    cmd = argv[0] if argv else "status"
    if cmd in ("-h", "--help", "help"):
        print(usage())
        return 0
    if cmd == "list":
        return show_list()
    if cmd == "status":
        return status()
    if cmd == "serve":
        return serve()
    if cmd == "stop":
        return stop(argv[1:])
    if cmd == "log" and not own_log():
        return host_runs.command_log(argv[1:])
    if cmd == "open":
        if not argv[1:] or argv[1] in ("-h", "--help"):
            print(open_usage())
            return 0 if argv[1:] else 2
        signal.signal(signal.SIGINT, lambda *_: sys.exit(130))
        return send_op({"op": "open", "argv": with_session_proxy(argv[1:])})
    if cmd in EDITS:
        try:
            request = parse_add(argv[1:]) if cmd == "add" else parse_remove(argv[1:])
        except RuleError as e:
            print(f"agentmeister host-run: {e}", file=sys.stderr)
            return 2
        signal.signal(signal.SIGINT, lambda *_: sys.exit(130))
        return send_op(request)
    signal.signal(signal.SIGINT, lambda *_: sys.exit(130))
    return call(cmd, argv[1:])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

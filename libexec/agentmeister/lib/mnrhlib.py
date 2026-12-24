import contextlib
import fcntl
import json
import os
import re
import shlex
import shutil
import stat
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
# Папка Claude Code; MNRH_CLAUDE_HOME подменяет ее в тестах
CLAUDE_HOME = os.environ.get("MNRH_CLAUDE_HOME", os.path.join(HOME, ".claude"))
# Кеш agentmeister. Путь от mnrh, его же читает share/agentmeister/restart.zsh
CONFIG_HOME = os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config")
STATE_HOME = os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state")
CACHE_HOME = os.environ.get("XDG_CACHE_HOME") or os.path.join(HOME, ".cache")


# Раньше папки agentmeister звались mnrh. Пока их не перенесли (agentmeister migrate), то есть есть
# ~/.config/mnrh и нет ~/.config/agentmeister, все три места (config, cache, state) берутся по старому имени.
# Решение одно на все, по папке настроек: случайная пустая ~/.local/state/agentmeister его не меняет.
# ~/.config/mnrh считается своей, только если в ней есть что-то из LEGACY_MARKERS: config, scroll.json и другие
# файлы там же заводит и отдельная утилита mnrh. Тот же список в cli.sh, install_claude.sh, restart.zsh и AppDirs.
LEGACY_MARKERS = ('claude-setup.json', 'proxy', 'host-run', 'todo', 'remote', 'remote-answers')
LEGACY_DIRS = (not os.path.isdir(os.path.join(CONFIG_HOME, "agentmeister"))
               and any(os.path.lexists(os.path.join(CONFIG_HOME, "mnrh", m)) for m in LEGACY_MARKERS))


def app_dir(base):
    """Папка agentmeister в base: ~/.config, ~/.cache или ~/.local/state."""
    return os.path.join(base, "mnrh" if LEGACY_DIRS else "agentmeister")


CACHE = app_dir(os.path.join(HOME, ".cache"))
# Задания перезапуска для хука zsh (по имени tty) и сообщения после /restart, /forget, /slim (по id новой сессии)
RESTART_QUEUE = os.path.join(CACHE, "restart")
NOTICES = os.path.join(CACHE, "notice")
# id сессии Claude Code
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.realpath(__file__)))))
LOCAL_CLI = os.path.join(ROOT, "bin", "agentmeister")
# Команда agentmeister для хуков, MCP и перезапуска. Сначала из PATH: путь /opt/homebrew/bin/agentmeister
# переживает brew upgrade, а путь в Cellar нет.
CM = shutil.which("agentmeister") or LOCAL_CLI


@contextlib.contextmanager
def locked(path):
    """Замок на время чтения, правки и записи файла: второй процесс иначе затер бы чужую правку. Замок лежит рядом
    скрытым файлом, а не в самом path: тот заменяется целиком, и flock остался бы на старом файле."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(os.path.join(os.path.dirname(path), f".{os.path.basename(path)}.lock"), "a") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield


def write_text(path, text):
    """Заменить текстовый файл целиком и атомарно: обрыв посередине оставляет прежний файл. Права и ссылка на файл
    (например, в папку dotfiles) сохраняются."""
    path = os.path.realpath(path)
    try:
        mode = stat.S_IMODE(os.stat(path).st_mode)
    except FileNotFoundError:
        mode = None
    tmp = f"{path}.{os.getpid()}.tmp"
    try:
        with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write(text)
        if mode is not None:
            os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def write_json(path, data, mode=None, newline=False, keep=False, **dump):
    """Записать JSON атомарно: во временный файл рядом и os.replace. mode: права нового файла (с учетом umask),
    newline: перевод строки в конце; остальное уходит в json.dump. keep для чужих настроек, как в write_text: ссылка на
    файл (например, в папку dotfiles) и его права остаются."""
    rights = None
    if keep:
        path = os.path.realpath(path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with contextlib.suppress(FileNotFoundError):
            rights = stat.S_IMODE(os.stat(path).st_mode)
    tmp = f"{path}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o666 if mode is None else mode)
    try:
        # половина эмодзи (обрезанный где-то заголовок) в UTF-8 не пишется, и из-за одной такой сессии не сохранилось бы
        # ничего: она уходит знаком вопроса
        with os.fdopen(fd, "w", encoding="utf-8", errors="replace") as f:
            if rights is not None:
                os.fchmod(f.fileno(), rights)
            json.dump(data, f, **dump)
            if newline:
                f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def whole(text):
    """Текст из чужого JSON без половин эмодзи: символ, обрезанный где-то посередине, в UTF-8 не пишется и роняет
    вывод. Как и в write_json, на его месте знак вопроса. Не строка возвращается как есть."""
    try:
        if isinstance(text, str):
            text.encode("utf-8")
        return text
    except UnicodeEncodeError:
        return text.encode("utf-8", "replace").decode("utf-8")


def soft_stdout():
    """Страховка к whole(): символ, который не записать, выводится знаком вопроса, а не обрывает вывод посередине."""
    try:
        sys.stdout.reconfigure(errors="replace")
    except (AttributeError, ValueError):  # вывод подменили или закрыли
        pass


LOG_LIMIT = 1 << 20  # журнал длиннее обрезается до последней половины


def add_log(path, text):
    """Строка со временем в конец журнала. Папку не заводит: нет ее, нет и журнала."""
    try:
        with open(path, "a", encoding="utf-8", errors="replace") as f:
            f.write(time.strftime("%Y-%m-%d %H:%M:%S ") + text + "\n")
            if f.tell() <= LOG_LIMIT:
                return
        with open(path, "rb") as f:
            f.seek(-LOG_LIMIT // 2, os.SEEK_END)
            f.readline()  # начало первой строки осталось за границей
            keep = f.read()
        tmp = f"{path}.{os.getpid()}.tmp"
        try:
            with open(tmp, "wb") as f:
                os.fchmod(f.fileno(), os.stat(path).st_mode & 0o777)
                f.write(keep)
            os.replace(tmp, path)
        except OSError:
            os.remove(tmp)
    except OSError:
        pass


def hook_command(sub):
    agentmeister = shutil.which("agentmeister") or os.path.join(ROOT, "bin", "agentmeister")
    return f"{shlex.quote(agentmeister)} {sub}"


def is_hook(command, sub):
    """Наш хук agentmeister, claudemeister или mnrh claude."""
    return re.search(rf"(?:\bmnrh['\"]?\s+claude|(?:^|[/\s'\"])(?:agentmeister|claudemeister))"
                     rf"['\"]?\s+{re.escape(sub)}(?:\s|$)",
                     command or "") is not None


# Хук или statusLine, которые ставил mnrh claude setup: .../mnrh claude <команда>
# Хуки Claude Code, которые ставит agentmeister setup: (событие, команда agentmeister, async, matcher).
# Старые хуки mnrh claude <команда> setup заменяет этими. Поменял matcher: setup_steps.pending заметит и предложит setup.
HOOKS = [("SessionStart", "notice", False, None), ("SessionEnd", "session-end", False, None),
         ("UserPromptSubmit", "notify-hook", True, None), ("Stop", "notify-hook", True, None),
         ("StopFailure", "notify-hook", True, None), ("Notification", "notify-hook", True, None),
         ("PreToolUse", "guard-hook", False, "Bash|Read|Edit|Write|MultiEdit|NotebookEdit|Grep"),
         ("SessionStart", "humanize-hook", False, None), ("UserPromptSubmit", "humanize-hook", False, None),
         ("Stop", "humanize-hook", True, None), ("UserPromptSubmit", "translate-hook", False, None),
         ("PermissionRequest", "approve-hook", False, None),
         ("PostToolUse", "buildlog-hook", False, "Bash"), ("PreToolUse", "buildlog-hook", False, "Bash"),
         ("PostToolUseFailure", "buildlog-hook", True, "Bash")]
# Таймаут хука в секундах, если не 10. approve-hook ждет ответа из Telegram до 9,5 минуты (telegram_approve.WAIT).
# translate-hook ждет перевода до 8 секунд (translate.TIMEOUT).
HOOK_TIMEOUTS = {"approve-hook": 600, "translate-hook": 15}
STATUS_CMD = "statusline"
LEGACY_CALL = re.compile(r"(?:\bclaudemeister['\"]?|\bmnrh['\"]?\s+claude)\s+\S")
TTY = sys.stdout.isatty()


def parse_env(env=None):
    """Окружение для команд, чей вывод разбираем. В ru_RU ps и top пишут 0,1 вместо 0.1, и float() падает.
    LC_ALL перекрывает LC_NUMERIC, поэтому его значение переносим в LANG: язык сообщений остается тем же."""
    env = dict(os.environ if env is None else env)
    if env.get("LC_ALL"):
        env["LANG"] = env.pop("LC_ALL")
    env.pop("LC_ALL", None)
    env["LC_NUMERIC"] = "C"
    return env


# git для опроса репозитория: приложение и команды зовут его вне песочницы, а .git/config мог записать агент из нее или
# принести чужой архив. core.fsmonitor запускает программу на каждом status, log.showSignature зовет gpg.program на log.
# Фильтры clean так не закрыть. Вызовам, которые просят diff, добавлять --no-ext-diff и --no-textconv.
GIT = ["git", "-c", "core.fsmonitor=false", "-c", "log.showSignature=false"]


def run(cmd, timeout=30, env=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=parse_env(env)).stdout
    except (subprocess.TimeoutExpired, FileNotFoundError, PermissionError):
        return ""


def paint(text, code):
    return f"\033[{code}m{text}\033[0m" if TTY else text


OK = paint("✓", "32")
WARN = paint("!", "33")
BAD = paint("✗", "31")


def tilde(path):
    # только сама домашняя папка или путь внутри нее: /Users/mnrh-old не должен стать ~-old
    return "~" + path[len(HOME):] if path == HOME or path.startswith(HOME + "/") else path


def has_flag(args, *names):
    return any(a in args for a in names)


SETTINGS_NAMES = {
    "settings": ("Системные настройки", "System Settings"),
    "privacy": ("Конфиденциальность и безопасность", "Privacy & Security"),
    "automation": ("Автоматизация", "Automation"),
    "screen": ("Запись экрана и аудио", "Screen & System Audio Recording"),
    "notifications": ("Уведомления", "Notifications"),
    "allow": ("Разрешить уведомления", "Allow notifications"),
    "general": ("Основные", "General"),
    "login": ("Объекты входа и расширения", "Login Items & Extensions"),
}
_english = None


def system_english():
    global _english
    if _english is None:
        langs = run(["defaults", "read", "-g", "AppleLanguages"], timeout=5)
        m = re.search(r'"?([A-Za-z]{2})', langs)
        _english = not m or m.group(1).lower() != "ru"  # русский, только если он первый в macOS
    return _english


def lang():
    """Язык интерфейса: AGENTMEISTER_LANG=ru|en (для тестов и make test), иначе lang=ru или lang=en в config,
    иначе русский, если он первый в macOS, и английский во всех остальных случаях."""
    forced = os.environ.get("AGENTMEISTER_LANG", "").lower()
    if forced in ("ru", "en"):
        return forced
    value = read_config().get("lang", "").lower()
    if value in ("ru", "en"):
        return value
    return "en" if system_english() else "ru"


def tr(ru, en):
    return en if lang() == "en" else ru


LOCALE_VARS = ("LANG", "LC_ALL")


def drop_proxy_tz(env):
    """Вернуть TZ, каким он был до сессии через proxy. MNRH_PROXY_TZ отмечает пояс, который поставил proxy,
    MNRH_PROXY_TZ_WAS хранит свой TZ пользователя (нет переменной значит, что его не было)."""
    zone = env.pop("MNRH_PROXY_TZ", None)
    was = env.pop("MNRH_PROXY_TZ_WAS", None)
    if zone and env.get("TZ") == zone:
        if was is None:
            env.pop("TZ", None)
        else:
            env["TZ"] = was
    return env


def drop_proxy_locale(env):
    """Вернуть LANG и LC_ALL, какими они были до сессии через proxy. MNRH_PROXY_LOCALE отмечает язык, который
    поставил proxy, а MNRH_PROXY_<имя>_WAS хранит прежнее значение (нет переменной значит, что его не было).
    Свой язык, заданный уже внутри сессии, остается."""
    locale = env.pop("MNRH_PROXY_LOCALE", None)
    for name in LOCALE_VARS:
        was = env.pop(f"MNRH_PROXY_{name}_WAS", None)
        if locale and env.get(name) == locale:
            if was is None:
                env.pop(name, None)
            else:
                env[name] = was
    return env


def settings_name(key):
    names = SETTINGS_NAMES.get(key)
    return (names[1] if system_english() else names[0]) if names else key


def settings_path(*keys):
    return " → ".join(settings_name(k) for k in keys)


CONFIG = os.path.join(app_dir(CONFIG_HOME), "config")
# удаленный доступ с телефона (remote.py): ключ Mac, токен ретранслятора, телефоны. Песочнице закрыта целиком
REMOTE_DIR = os.path.join(app_dir(CONFIG_HOME), "remote")
# Ответы телефона на запросы разрешения: пишет только приложение, сессиям в песочнице закрыто на запись
REMOTE_ANSWERS_DIR = os.path.join(app_dir(CONFIG_HOME), "remote-answers")
DEFAULT_DEV = os.path.join(HOME, "Developer")
TOSSLING_PATHS = tuple(os.path.join(d, name) for name in ("tossling", "tossy")
                    for d in ("/opt/homebrew/bin", "/usr/local/bin", os.path.join(HOME, ".local", "bin")))


def tossling_path():
    for name in ("tossling", "tossy"):
        found = shutil.which(name)
        if found:
            return found
    return next((p for p in TOSSLING_PATHS if os.access(p, os.X_OK)), None)


# последним promptsill внутри Agentmeister.app: CLI оттуда же лежит в Contents/Resources/agentmeister
PROMPTSILL_PATHS = tuple(os.path.join(d, "promptsill")
                         for d in ("/opt/homebrew/bin", "/usr/local/bin", os.path.join(HOME, ".local", "bin"),
                                   os.path.join(os.path.dirname(ROOT), "promptsill")))
PROMPTSILL_HINT = "brew install kopylovis/tap/promptsill"


def promptsill_path():
    forced = os.environ.get("MNRH_PROMPTSILL")
    if forced is not None:
        return forced if os.access(forced, os.X_OK) else None
    return shutil.which("promptsill") or next((p for p in PROMPTSILL_PATHS if os.access(p, os.X_OK)), None)


BADGES = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.join(HOME, ".local", "state"), "promptsill", "badges")


def badge(name, data=None, refresh=False):
    """Метка во второй строке promptsill (файл в BADGES); data=None убирает ее."""
    path = os.path.join(BADGES, name + ".json")
    try:
        if data is None:
            os.remove(path)
        elif refresh or not os.path.exists(path):
            os.makedirs(BADGES, exist_ok=True)
            write_json(path, data, ensure_ascii=False)
    except OSError:
        pass


def read_keys(path):
    """Строки ключ=значение из файла. OSError, если его не прочитать."""
    conf = {}
    with open(path, encoding="utf-8", errors="surrogateescape") as f:
        for line in f:
            key, sep, value = line.strip().partition("=")
            if sep:
                conf[key.strip()] = value.strip()
    return conf


def read_config():
    try:
        return read_keys(CONFIG)
    except OSError:
        return {}


# Выключатели защиты лежат не в config, а в папке proxy: config сессии из песочницы открыт на запись, и она выключила бы
# guard или строгий режим всем следующим сессиям. Папка proxy закрыта (proxy.sandbox_profile_lines).
# Чат Telegram и кнопки разрешений тоже: иначе сессия отправила бы запросы всех сессий в чужой чат.
TELEGRAM_KEYS = ("telegram_chat", "telegram_approve")
SWITCH_KEYS = ("guard", "guard_skip", "guard_secrets", "proxy_strict", "proxy_check_url", "proxy_probe_url", *TELEGRAM_KEYS)
SWITCH_HEAD = "# Защита agentmeister и чат Telegram. Меняют их команды agentmeister guard, proxy и notify telegram.\n" \
              "# Сессии через proxy файл закрыт.\n"


class SwitchesClosed(OSError):
    """Файл выключателей не записать: из песочницы proxy он закрыт."""

    def __str__(self):
        return tr("защиту из сессии через proxy не поменять. Выполни команду в обычном терминале или поменяй в "
                  "Настройках Agentmeister",
                  "a proxied session can't change protection settings. Run the command in a regular terminal or change "
                  "them in Agentmeister Settings")


def switches_path():
    return os.path.join(os.path.dirname(CONFIG), "proxy", "switches")


def read_switches():
    """Выключатели защиты. Пока файла нет (прежняя версия, сессий через proxy не было), они в config. Ключи Telegram
    переехали позже остальных: в файле прежней версии их нет, и до переезда они тоже в config."""
    try:
        found = read_keys(switches_path())
        old = () if telegram_moved(found) else TELEGRAM_KEYS
    except OSError:
        found, old = {}, SWITCH_KEYS
    if old:
        found.update((k, v) for k, v in read_config().items() if k in old)
    return {k: v for k, v in found.items() if v}


def telegram_moved(switches):
    """Чат записан в закрытый файл, пусть и пустой: config о Telegram больше не спрашиваем."""
    return "telegram_chat" in switches


def migrate_switches():
    """Перенести выключатели из config в закрытый файл. Лаунчер зовет это до песочницы, поэтому сессия их уже не
    поменяет. Строки в config остаются для agentmeister прежней версии, эта их больше не читает."""
    path = switches_path()
    if not os.path.exists(path):
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        old = {"telegram_chat": "", **read_switches()}
        write_text(path, SWITCH_HEAD + "".join(f"{k}={old[k]}\n" for k in SWITCH_KEYS if k in old))
    elif not telegram_moved(read_keys(path)):
        old = {"telegram_chat": "", **read_switches()}
        write_keys(path, {k: old.get(k) for k in TELEGRAM_KEYS})


def write_switches(**values):
    """Поменять выключатели, None возвращает значение по умолчанию. SwitchesClosed, если файл закрыт: без значений это
    просто проверка."""
    try:
        migrate_switches()
        write_keys(switches_path(), values)
    except OSError as e:
        raise SwitchesClosed(e.errno, e.strerror, e.filename) from e
    if values:
        write_config(**values)


def user_env(name):
    """Переменная, которую задает сам пользователь: AGENTMEISTER_<name>, а старое имя MNRH_<name> тоже читается."""
    return os.environ.get("AGENTMEISTER_" + name) or os.environ.get("MNRH_" + name)


def config_int(key, default, low, high):
    """Целое из config в пределах [low, high]; пустое или неверное значение дает default."""
    try:
        value = int(read_config().get(key, ""))
    except ValueError:
        return default
    return value if low <= value <= high else default


def write_config(**values):
    """Поменять ключи в config, None убирает ключ. Остальные строки, и комментарии тоже, остаются как были."""
    write_keys(CONFIG, values)


def write_keys(path, values):
    with locked(path):
        try:
            with open(path, encoding="utf-8", errors="surrogateescape") as f:
                lines = f.read().rstrip("\n").split("\n")
        except FileNotFoundError:
            lines = []
        left, out = dict(values), []
        for line in lines if lines != [""] else []:
            key, sep, _ = line.partition("=")
            key = key.strip()
            if not sep or key not in values:
                out.append(line)
            elif left.get(key) is not None:
                out.append(f"{key}={left.pop(key)}")
        out += [f"{key}={value}" for key, value in left.items() if value is not None]
        write_text(path, "".join(line + "\n" for line in out))


def projects_dirs():
    """Папки с проектами (категории, а не сами проекты): projects=<путь>[:<путь>...] в config или AGENTMEISTER_PROJECTS,
    через двоеточие, как PATH. По умолчанию ~/Developer. Первая главная: в ней лежат worktree параллельных задач."""
    raw = user_env("PROJECTS") or read_config().get("projects") or DEFAULT_DEV
    out = []
    for part in raw.split(":"):
        part = part.strip()
        if part:
            path = os.path.abspath(os.path.expanduser(part))
            # одна и та же папка дважды (в том числе через ссылку) дала бы каждый проект дважды
            if all(os.path.realpath(path) != os.path.realpath(p) for p in out):
                out.append(path)
    return out or [DEFAULT_DEV]


def projects_dir():
    return projects_dirs()[0]


DEV = projects_dir()
DEVS = projects_dirs()  # на момент запуска; долгие процессы (MCP-сервер) зовут projects_dirs() заново


def project_name(cwd):
    """Имя проекта, если cwd лежит прямо в одной из папок проектов, иначе None."""
    for dev in projects_dirs():
        if cwd.startswith(dev + "/") and "/" not in cwd[len(dev) + 1:]:
            return cwd[len(dev) + 1:]
    return None


def project_entries():
    """Все подпапки папок проектов без скрытых, вместе со ссылками-псевдонимами (claudemeister -> agentmeister):
    по ним проект ищут по имени."""
    out = []
    for dev in projects_dirs():
        try:
            names = sorted(d for d in os.listdir(dev) if not d.startswith(".") and os.path.isdir(os.path.join(dev, d)))
        except OSError:
            continue
        out += [os.path.join(dev, name) for name in names]
    return out


def project_folders():
    """Проекты для списков: подпапки папок проектов по имени. Одноименные проекты из разных папок остаются оба.
    Ссылка на папку, которая и так в списке, пропускается, а сама папка остается, как в меню и в приложении."""
    entries = project_entries()
    real = {os.path.realpath(p) for p in entries if not os.path.islink(p)}
    seen, out = set(), []
    for path in entries:
        target = os.path.realpath(path)
        if (os.path.islink(path) and target in real) or target in seen:
            continue
        seen.add(target)
        out.append(path)
    return sorted(out, key=lambda p: (os.path.basename(p).lower(), p))


def project_label(path, folders=None):
    """Имя проекта для списков. Если такое имя есть и в другой папке проектов, к нему дописана папка
    (backend · Work), а если и папки называются одинаково, путь целиком."""
    name = os.path.basename(path)
    others = [p for p in (folders if folders is not None else project_folders()) if os.path.basename(p) == name]
    if len(others) < 2:
        return name
    parents = [os.path.basename(os.path.dirname(p)) for p in others]
    parent = os.path.basename(os.path.dirname(path))
    return f"{name} · {parent}" if parents.count(parent) == 1 else tilde(path)


def projects():
    return [p for p in project_folders() if os.path.isdir(os.path.join(p, ".git"))]


def confirm(question, assume_yes):
    import sys as _sys
    if assume_yes:
        return True
    if not _sys.stdin.isatty():
        print(tr("Не терминал, подтвердить нельзя. Повтори с -y", "Not a terminal, can't confirm. Run it again with -y"))
        _sys.exit(2)
    try:
        from menu import choice
        return choice(question, [("yes", tr("Да", "Yes"), "yд"), ("no", tr("Нет", "No"), "nн")], default=1, back="no",
                      esc=tr("нет", "no")) == "yes"
    except OSError:
        return input(f"{question} [y/N] ").strip().lower() in ("y", "yes", "д", "да")


def project_root(cwd=None):
    cwd = os.path.abspath(cwd or os.getcwd())
    out = run(["git", "-C", cwd, "rev-parse", "--show-toplevel"], timeout=5).strip()
    return out or cwd


def working_copy(path):
    """Корень рабочей копии git, в которой лежит папка, или None. То же, что git rev-parse --show-toplevel, но по
    файлам: путь бывает из записи чужой сессии, и git по нему не запускаем. У worktree и подмодуля .git это файл,
    поэтому они считаются отдельными копиями."""
    try:
        folder = os.path.realpath(path)
        if not os.path.isdir(folder):
            return None
    except (OSError, TypeError, ValueError):
        return None
    while True:
        dot = os.path.join(folder, ".git")
        if os.path.isfile(dot) or os.path.isfile(os.path.join(dot, "HEAD")):
            return folder
        up = os.path.dirname(folder)
        if up == folder:
            return None
        folder = up


def find_project(query=None, cwd=None):
    if not query:
        return project_root(cwd), None
    if query in ("~", "root", "home"):
        return HOME, None
    path = os.path.abspath(os.path.expanduser(query))
    if os.path.isdir(path) and ("/" in query or query.startswith(("~", "."))):
        return project_root(path), None
    folders = project_entries()
    hits = [d for d in folders if os.path.basename(d).lower() == query.lower()] or \
        [d for d in folders if os.path.basename(d).lower().startswith(query.lower())]
    # ссылка и папка, на которую она ведет, это один проект
    unique = {}
    for d in hits:
        unique.setdefault(os.path.realpath(d), d)
    hits = list(unique.values())
    if len(hits) == 1:
        return hits[0], None
    if hits:
        found = ', '.join(tilde(d) for d in hits)
        return None, tr(f"«{query}» подходит к нескольким проектам: {found}, укажи путь",
                        f"\"{query}\" matches several projects: {found}, give the path")
    roots = ', '.join(tilde(d) for d in projects_dirs())
    return None, tr(f"проекта «{query}» нет в {roots}", f"no project \"{query}\" in {roots}")

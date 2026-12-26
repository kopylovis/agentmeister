import contextlib
import json
import os
import re
import secrets
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CACHE, HOME, UUID_RE, read_config, settings_name, settings_path, tilde, tr, write_config, write_json
from swiftagent import SwiftAgent
import apprise_channel
import bark_channel
import channels
import gotify_channel
import keychain
import ntfy_alert
import ntfy_channel
import presence
import pushover_channel
import session_signals
import sounds
import telegram
import webhook_channel

AGENT = SwiftAgent("notify", "agentmeister Notify", "com.agentmeister.notify")
# Так приложение называлось, пока было частью mnrh. После сборки нового его удаляем.
OLD_APP = os.path.join(HOME, "Library", "Application Support", "mnrh", "mnrh Notify.app")
OLD_CLAUDE_APP = os.path.join(HOME, "Library", "Application Support", "claudemeister", "claudemeister Notify.app")
STATE = os.path.join(CACHE, "notify")
DEFAULT_AFTER = 20
TERMINALS = {"com.apple.Terminal": "Terminal", "com.googlecode.iterm2": "iTerm2"}
# Десктопный Agentmeister: его вкладка кладет свой id в AGENTMEISTER_TAB, а не ищется по tty через ps.
# Приложение пишет в FRONT, какая вкладка выбрана и активно ли окно, и забирает из FOCUS запрос открыть вкладку.
APP_BUNDLE = "com.agentmeister.app"
APP_TAB_ENV = "AGENTMEISTER_TAB"
APP_DIR = os.path.join(CACHE, "app")
APP_FRONT = os.path.join(APP_DIR, "front.json")
APP_FOCUS = os.path.join(APP_DIR, "focus.json")

FOCUS = {
    "Terminal": '''
on run argv
  tell application "Terminal"
    repeat with w in windows
      repeat with t in tabs of w
        if tty of t is (item 1 of argv) then
          set selected of t to true
          set index of w to 1
          activate
          return "ok"
        end if
      end repeat
    end repeat
  end tell
  return "notfound"
end run''',
    "iTerm2": '''
on run argv
  tell application "iTerm2"
    repeat with w in windows
      repeat with t in tabs of w
        repeat with s in sessions of t
          if tty of s is (item 1 of argv) then
            select w
            tell t to select
            tell s to select
            activate
            return "ok"
          end if
        end repeat
      end repeat
    end repeat
  end tell
  return "notfound"
end run''',
}

# Сессия iTerm2 по ее id, а не по tty: в песочнице proxy-сессии ps не запустить, и tty не узнать.
# id приходит в ITERM_SESSION_ID ("w0t3p0:<GUID>"), в словаре AppleScript это свойство id у session.
ITERM_BUNDLE = "com.googlecode.iterm2"
GUID_RE = re.compile(r"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$")
FOCUS_ITERM_ID = '''
on run argv
  tell application "iTerm2"
    repeat with w in windows
      repeat with t in tabs of w
        repeat with s in sessions of t
          if id of s is (item 1 of argv) then
            select w
            tell t to select
            tell s to select
            activate
            return "ok"
          end if
        end repeat
      end repeat
    end repeat
  end tell
  return "notfound"
end run'''
SELECTED_ITERM_ID = 'tell application "iTerm2" to return id of current session of current window'

SELECTED = {
    "Terminal": 'tell application "Terminal" to return tty of selected tab of front window',
    "iTerm2": 'tell application "iTerm2" to return tty of current session of current window',
}


def usage():
    topic = ntfy_alert.AGENTMEISTER_TOPIC
    print(tr("agentmeister notify              уведомления, когда Claude ждёт тебя: состояние",
             "agentmeister notify              notifications when Claude is waiting for you: status"))
    print(tr("agentmeister notify on | off     включить или выключить",
             "agentmeister notify on | off     turn on or off"))
    print(tr(f"agentmeister notify after <сек>  о готовом ответе — только если ход шёл дольше (сейчас "
             f"{after()} с, по умолчанию {DEFAULT_AFTER})",
             f"agentmeister notify after <sec>  notify about a finished reply only if the turn took longer (now "
             f"{after()}s, default {DEFAULT_AFTER})"))
    print(tr("agentmeister notify sound        звуки событий и список, из чего выбрать",
             "agentmeister notify sound        the sounds of events and the list to choose from"))
    print(tr("  … sound [done|ask|subtask] <звук>|default|off   агент закончил (по умолчанию), спрашивает, подзадача",
             "  … sound [done|ask|subtask] <name>|default|off   agent finished (the default), asks, subtask"))
    print(tr("  … sound add <файл> | remove <имя>               свой звук, например с телефона",
             "  … sound add <file> | remove <name>              your own sound, from a phone for example"))
    print(tr(f"agentmeister notify away <сек>   через сколько секунд без мыши и клавиатуры ты не за Mac, общее для "
             f"всех каналов на телефон (сейчас {presence.away_after()} с)",
             f"agentmeister notify away <sec>   seconds without mouse and keyboard after which you are away from the "
             f"Mac, shared by all phone channels (now {presence.away_after()}s)"))
    print(tr("agentmeister notify test        показать пробное уведомление",
             "agentmeister notify test        show a test notification"))
    print(tr("agentmeister notify telegram    ещё и в Telegram, когда ты не за Mac: подключить бота",
             "agentmeister notify telegram    also send to Telegram when you are away from the Mac: connect the bot"))
    print(tr(f"agentmeister notify tossling away  ещё и в Tossling на телефон (канал {topic}), когда ты не за Mac",
             f"agentmeister notify tossling away  also send to Tossling on the phone (channel {topic}) when you are away from the Mac"))
    print(tr("  … tossling always | off | test | body full|title | server <url>|auto | token [off]  (phone то же самое)",
             "  … tossling always | off | test | body full|title | server <url>|auto | token [off]  (phone is the same)"))
    print(tr("agentmeister notify ntfy        ещё и в ntfy (ntfy.sh или свой сервер): подключить, -h подробнее",
             "agentmeister notify ntfy        also send to ntfy (ntfy.sh or your own server): connect, -h for more"))
    print(tr("agentmeister notify bark        ещё и в Bark на iPhone, можно с шифрованием: подключить, -h подробнее",
             "agentmeister notify bark        also send to Bark on the iPhone, encryption optional: connect, -h for more"))
    print(tr("agentmeister notify gotify      ещё и в Gotify на Android, свой сервер: подключить, -h подробнее",
             "agentmeister notify gotify      also send to Gotify on Android, your own server: connect, -h for more"))
    print(tr("agentmeister notify webhook     ещё и POST с JSON на свой адрес: подключить, -h подробнее",
             "agentmeister notify webhook     also POST JSON to your own URL: connect, -h for more"))
    print(tr("agentmeister notify pushover    ещё и в Pushover: подключить, -h подробнее",
             "agentmeister notify pushover    also send to Pushover: connect, -h for more"))
    print(tr("agentmeister notify apprise     ещё и через apprise и его config: -h подробнее",
             "agentmeister notify apprise     also send through apprise and its config: -h for more"))
    print(tr("  … telegram test | off | always | away <сек>", "  … telegram test | off | always | away <sec>"))
    print(tr("  … telegram setup --stdin [--force]  токен из stdin (так подключает приложение); --force и с ботом плагина",
             "  … telegram setup --stdin [--force]  the token from stdin (the app connects this way); --force even with the plugin's bot"))
    print(tr("  … telegram approve on | off  разрешать и отклонять запросы Claude кнопками в Telegram, когда ты не за Mac",
             "  … telegram approve on | off  allow or deny Claude's requests with Telegram buttons when you are away from the Mac"))
    print()
    print(tr("Уведомление приходит, если Claude просит разрешение или задаёт вопрос, долго ждёт ответа\n"
             "или закончил долгий ход, а ты смотришь не на его вкладку. Нажатие переключает на неё\n"
             "(Terminal и iTerm2 — на саму вкладку, в IDE — на окно приложения).\n"
             "Ставит agentmeister setup: хуки UserPromptSubmit, Stop и Notification, для кнопок в Telegram — PermissionRequest.",
             "A notification comes when Claude asks for permission or asks a question, waits a long time for a reply\n"
             "or finishes a long turn while you are not looking at its tab. Clicking it switches to that tab\n"
             "(Terminal and iTerm2 switch to the tab itself, an IDE to the app window).\n"
             "Installed by agentmeister setup: UserPromptSubmit, Stop and Notification hooks, PermissionRequest for Telegram buttons."))


def enabled():
    return read_config().get("notify", "on") != "off"


def after():
    try:
        return max(0, int(read_config().get("notify_after", DEFAULT_AFTER)))
    except ValueError:
        return DEFAULT_AFTER


def sound_file(event="done"):
    """Имя файла в ~/Library/Sounds для уведомления о событии или None без звука."""
    known = sounds.sources()
    sound = sounds.chosen(event, known)
    if sound is None:
        return None
    try:
        return sounds.installed(sound, known)
    except (OSError, sounds.SoundError) as exc:
        log_error(f"sound {sound}: {exc}")
    try:
        return sounds.installed("own:Prompt", known)
    except OSError as exc:
        log_error(f"Prompt: {exc}")
        return "Agentmeister-Prompt.wav"


def sound_label(sound):
    """Chord (iPhone), у своих звуков одно имя."""
    if sound is None:
        return tr("выключен", "off")
    group, _, name = sound.partition(":")
    place = {"mac": "macOS", "iphone": "iPhone", "file": tr("свой файл", "your file")}.get(group)
    return f"{name} ({place})" if place else name


SOUND_EVENTS = {"done": ("агент закончил", "agent finished"), "ask": ("агент спрашивает", "agent asks"),
                "subtask": ("подзадача закончилась", "subtask finished")}


def sound_command(rest):
    """agentmeister notify sound …"""
    event = "done"
    if rest and rest[0] == "add" and len(rest) == 2:
        try:
            print(sound_label(sounds.add(rest[1])))
            return 0
        except (OSError, sounds.SoundError) as exc:
            print({"missing": tr("Такого файла нет", "No such file"),
                   "big": tr("Файл больше 20 МБ", "The file is over 20 MB"),
                   "name": tr("Переименуй файл: в имени нужны буквы или цифры", "Rename the file: the name needs letters or digits"),
                   "format": tr("macOS не смогла прочитать этот звук", "macOS couldn't read this sound")}
                  .get(getattr(exc, "kind", ""), str(exc)), file=sys.stderr)
            return 1
    if rest and rest[0] == "remove" and len(rest) == 2:
        if sounds.remove(rest[1]):
            print(tr("Звук удален", "Sound removed"))
            return 0
        print(tr("Такого добавленного звука нет", "There is no such added sound"), file=sys.stderr)
        return 1
    if rest and rest[0] == "migrate" and len(rest) == 3:  # зовет приложение, один раз
        sounds.migrate(rest[1] == "on", rest[2] == "on")
        for name in ("done", "ask"):
            sound_file(name)
        return 0
    if rest and rest[0] in sounds.EVENTS:
        event, rest = rest[0], rest[1:]
        if not rest:
            print(sound_label(sounds.chosen(event)))
            return 0
    known = sounds.sources()
    if not rest:
        for key, (ru, en) in SOUND_EVENTS.items():
            print(f"{key:8} {tr(ru, en)}: {sound_label(sounds.chosen(key, known))}")
        groups = {}
        for sound in known:
            groups.setdefault(sound.partition(":")[0], []).append(sound.partition(":")[2])
        for group, names in groups.items():
            print(f"\n{group}: " + ", ".join(names))
        return 0
    if len(rest) != 1:
        return None
    if rest[0] in ("on", "default", "off"):
        value = "off" if rest[0] == "off" else None
    else:
        value = sounds.find(rest[0], known)
        if not value:
            print(tr(f"Звука {rest[0]} нет. Список: agentmeister notify sound",
                     f"There is no sound {rest[0]}. The list: agentmeister notify sound"), file=sys.stderr)
            return 1
    sounds.choose(event, value)
    # перевести звук iPhone сразу: хук сессии живет недолго и в песочнице
    sound_file(event)
    print(f"{tr(*SOUND_EVENTS[event])}: {sound_label(sounds.chosen(event, known))}")
    return 0


def ensure_app(background=False):
    """Приложение уведомлений собрано и свежее. setup и notify test собирают сразу. Хук (background=True)
    живет 10 с, swiftc в нем не успеет: сборку он запускает в фоне и сейчас отвечает False."""
    if not os.path.exists(AGENT.src):
        return False
    try:
        if background:
            if AGENT.needs_build():
                start_build()
                return False
        else:
            with contextlib.redirect_stdout(sys.stderr):
                AGENT.build()
    except (SystemExit, OSError) as exc:
        log_error(f"{AGENT.display}: {exc}")
        if background:
            return False
    ok = os.access(AGENT.bin, os.X_OK)
    if ok:
        for legacy in (OLD_APP, OLD_CLAUDE_APP):
            if os.path.isdir(legacy):
                shutil.rmtree(legacy, ignore_errors=True)
        with contextlib.suppress(OSError):
            os.rmdir(os.path.dirname(OLD_CLAUDE_APP))
    return ok


def start_build():
    """Собрать приложение отдельным процессом, который переживет хук."""
    if AGENT.building():
        log_error(f"{AGENT.display} уже собирается, уведомление показал через osascript")
        return False
    if not shutil.which("swiftc"):
        log_error(f"{AGENT.display}: нет swiftc, нужен xcode-select --install; уведомление показал через osascript")
        return False
    subprocess.Popen([sys.executable, os.path.abspath(__file__), "build-app"], stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, cwd="/")
    log_error(f"{AGENT.display} собирается в фоне, уведомление показал через osascript")
    return True


FALLBACK = '''
on run argv
  set {t, s, b, snd} to argv
  if snd is "" then
    display notification b with title t subtitle s
  else
    display notification b with title t subtitle s sound name snd
  end if
end run'''


def fallback_post(title, subtitle, body, event="done"):
    """Уведомление без нашего приложения, пока оно собирается: нажатие не переключит на вкладку."""
    snd = ""
    file = event and sound_file(event)
    if file and os.path.exists(os.path.join(HOME, "Library", "Sounds", file)):
        snd = os.path.splitext(file)[0]
    try:
        r = subprocess.run(["osascript", "-e", FALLBACK, title, subtitle, body, snd],
                           capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return f"osascript: {exc}"
    return "ok" if r.returncode == 0 else f"osascript: {r.stderr.strip()}"


def launch(args):
    try:
        subprocess.Popen([AGENT.bin, *args], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError as exc:
        return f"{AGENT.display}: {exc.strerror}"
    return "ok"


def post(title, subtitle, body, sid, click=None, wait=False, event="done"):
    """event: чей звук играть (sounds.EVENTS), None беззвучно."""
    args = ["post", "--title", title, "--subtitle", subtitle, "--body", body, "--id", sid]
    if click:
        args += ["--click", click]
    args += ["--sound", event and sound_file(event) or "off"]
    with tempfile.TemporaryDirectory(prefix="agentmeister-notify-") as directory:
        result = os.path.join(directory, "result")
        started = launch(args + ["--result", result])
        if started != "ok":
            return started
        deadline = time.monotonic() + (60 if wait else 3)
        while time.monotonic() < deadline:
            if os.path.exists(result):
                with open(result) as f:
                    return f.read().strip()
            time.sleep(0.1)
        return "timeout"


def osascript(script, *args, timeout=5):
    try:
        r = subprocess.run(["osascript", "-e", script, *args], capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return r.stdout.strip() if r.returncode == 0 else ""


def front_bundle():
    try:
        front = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True, timeout=3).stdout.strip()
        out = subprocess.run(["lsappinfo", "info", "-only", "bundleid", front],
                             capture_output=True, text=True, timeout=3).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""
    m = re.search(r'"CFBundleIdentifier"="([^"]*)"', out)
    return m.group(1) if m else ""


def app_tab():
    """id вкладки десктопного Agentmeister, в которой идет эта сессия, или пусто."""
    tab = os.environ.get(APP_TAB_ENV, "").lower()
    return tab if UUID_RE.match(tab) else ""


def iterm_session():
    """"iterm:<GUID>" из ITERM_SESSION_ID, если сессия идет в iTerm2, иначе пусто. Одной переменной мало:
    ITERM_SESSION_ID наследуют и программы, запущенные из iTerm2 в другом терминале или IDE."""
    if os.environ.get("TERM_PROGRAM") != "iTerm.app" and os.environ.get("LC_TERMINAL") != "iTerm2":
        return ""
    guid = os.environ.get("ITERM_SESSION_ID", "").rpartition(":")[2]
    return "iterm:" + guid if GUID_RE.match(guid) else ""


def app_front():
    """Вкладка, которая сейчас выбрана в активном окне Agentmeister, или пусто, если окно не впереди."""
    try:
        with open(APP_FRONT) as f:
            front = json.load(f)
    except (OSError, ValueError):
        return ""
    return str(front.get("tab") or "").lower() if isinstance(front, dict) and front.get("active") else ""


def focus_app(tab, sid=""):
    """Клик по уведомлению из вкладки Agentmeister: запрос в файл, который приложение забирает само, и ссылка
    agentmeister://, которая выводит окно вперед, если приложение собрано в .app. Id сессии нужен, когда вкладки
    с этим id уже нет: приложение найдет вкладку с той же сессией или продолжит ее в новой."""
    if not UUID_RE.match(tab):
        return 1
    sid = sid if UUID_RE.match(sid or "") else ""
    request = {"tab": tab, "at": time.time()}
    if sid:
        request["session"] = sid
    try:
        os.makedirs(APP_DIR, exist_ok=True)
        write_json(APP_FOCUS, request)
    except OSError:
        pass
    url = f"agentmeister://focus?tab={tab}" + (f"&session={sid}" if sid else "")
    if subprocess.run(["open", url], capture_output=True).returncode != 0:
        # ссылка работает, только если LaunchServices знает Agentmeister.app; иначе хотя бы выводим приложение,
        # а запрос оно заберет из focus.json
        subprocess.run(["open", "-b", APP_BUNDLE], capture_output=True)
    return 0


def watching(bundle, tty):
    if bundle == APP_BUNDLE and tty.startswith("app:"):
        return app_front() == tty[4:]
    if not bundle or front_bundle() != bundle:
        return False
    if tty.startswith("iterm:"):
        return osascript(SELECTED_ITERM_ID).lower() == tty[6:].lower()
    term = TERMINALS.get(bundle)
    if not term:
        return True
    return osascript(SELECTED[term]) == tty


PHONE_ID_RE = re.compile(r"[0-9a-f]{8}")


def focus_mac(mac, tab=""):
    """Клик по уведомлению другого Mac: окно Agentmeister переходит к нему и открывает вкладку."""
    if not PHONE_ID_RE.fullmatch(mac):
        return 1
    url = f"agentmeister://mac?id={mac}" + (f"&tab={tab}" if UUID_RE.match(tab or "") else "")
    if subprocess.run(["open", url], capture_output=True).returncode != 0:
        subprocess.run(["open", "-b", APP_BUNDLE], capture_output=True)
    return 0


def focus(tty, bundle, sid=""):
    if tty == "mac":
        return focus_mac(bundle, sid)
    if tty.startswith("app:"):
        return focus_app(tty[4:], sid)
    if tty.startswith("iterm:"):
        if GUID_RE.match(tty[6:]) and osascript(FOCUS_ITERM_ID, tty[6:]) == "ok":
            return 0
        subprocess.run(["open", "-b", ITERM_BUNDLE], capture_output=True)
        return 0
    term = TERMINALS.get(bundle)
    if term and tty and osascript(FOCUS[term], tty) == "ok":
        return 0
    if bundle:
        subprocess.run(["open", "-b", bundle], capture_output=True)
    return 0


def state_path(sid):
    return os.path.join(STATE, sid + ".json")


def load_state(sid):
    try:
        with open(state_path(sid)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(sid, st):
    if os.path.islink(STATE):  # подменила сессия: в чужую папку не пишем
        return
    os.makedirs(STATE, exist_ok=True)
    write_json(state_path(sid), st)


def prune_states():
    """Убрать записи старше недели. Папку может подменить ссылкой сессия из песочницы, а хук сессии напрямую идет вне ее:
    смотрим только в саму папку и удаляем только свои файлы."""
    cutoff = time.time() - 7 * 86400
    try:
        folder = os.open(STATE, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        return
    try:
        for name in os.listdir(folder):
            with contextlib.suppress(OSError):
                if name.endswith((".json", ".tmp", ".log")) and os.stat(name, dir_fd=folder, follow_symlinks=False).st_mtime < cutoff:
                    os.unlink(name, dir_fd=folder)
    finally:
        os.close(folder)


CODE_SPAN = re.compile(r"(`+)(?!`)(.+?)(?<!`)\1(?!`)")
# строка-разделитель таблицы: |---|:--:|
TABLE_RULE = re.compile(r"^[ \t]*\|?[ \t:|-]*-[ \t:|-]*\|[ \t:|-]*$", re.M)
TABLE_ROW = re.compile(r"^[ \t]*\|.*$", re.M)
# заголовок, цитата и пункт списка со звездочкой в начале строки
LINE_MARK = re.compile(r"^(?:[ \t]*(?:#{1,6}(?=[ \t])|>+(?=[ \t]|$)|\*(?=[ \t])))+[ \t]*", re.M)
# выделение: пара звездочек или подчеркиваний на границах слов, после пары может идти русское окончание (**PR**ы). Внутри
# слова это часть имени, *.py и **kwargs не пара. С точки и косой черты начинаются маски (**/*.kt), парой они бывают только
# вокруг одного имени: **.env**, **/compact**
STARS = re.compile(r"(?<![\w*])(\*{1,3})(?:(?=[^\s*/.,;:)])|(?=[/.]\w[^\s*]*[^\s*/]\1))(.+?)(?<=[^\s*])\1(?![A-Za-z0-9_*])")
UNDERSCORES = re.compile(r"(?<!\w)(_{1,2})(?=[^\s_])(.+?)(?<=[^\s_])\1(?!\w)")


def without_markup(text):
    """Текст ответа без разметки Markdown. Символы внутри слов и в коде остаются: parse_config, 2*3, a > b, #12."""
    code = []

    def keep(m):
        code.append(m[2].strip())
        return f"\ue000{len(code) - 1}\ue001"

    def underscored(m):
        # __init__ и __main__ это имена, а не жирный текст
        return m[0] if m[1] == "__" and re.fullmatch(r"[A-Za-z0-9_]+", m[2]) else m[2]

    text = CODE_SPAN.sub(keep, re.sub(r"[\ue000\ue001]", "", text)).replace("`", "")
    text = TABLE_ROW.sub(lambda m: m[0].replace("|", " "), TABLE_RULE.sub("", text))
    text = UNDERSCORES.sub(underscored, STARS.sub(r"\2", LINE_MARK.sub("", text)))
    return re.sub(r"\ue000(\d+)\ue001", lambda m: code[int(m[1])], text)


def plain(text, n=180):
    text = re.sub(r"```.*?```", " ", text or "", flags=re.S)
    # в баннер попадет только начало, разбирать весь длинный ответ незачем
    text = " ".join(without_markup(text[: n * 20]).split())
    return text if len(text) <= n else text[: n - 1] + "…"


def oneline(text, n=180):
    text = " ".join((text or "").split())
    return text if len(text) <= n else text[: n - 1] + "…"


# ntfy и Tossling принимают сообщение до 4096 байт, длиннее сервер превращает его во вложение.
# Запас оставлен на "Нужен ответ. " перед текстом.
FULL_BYTES = 3800


def full_text(text, limit=FULL_BYTES):
    """Текст для ленты Tossling и ntfy: Markdown как есть, обрезан по байтам UTF-8. Открытый блок кода закрывается,
    чтобы обрезка не превратила в код весь остаток сообщения."""
    text = (text or "").strip()
    data = text.encode()
    if len(data) <= limit:
        return text
    text = data[: limit - 8].decode(errors="ignore").rstrip() + "…"
    if text.count("```") % 2:
        text += "\n```"
    return text


def own_terminal():
    from claude_proc import RestartError, find_claude, ps
    try:
        pid = find_claude()
    except RestartError:
        return None
    tty = ps("tty", pid)
    if not tty or "?" in tty:
        return None
    return "/dev/" + tty if not tty.startswith("/dev/") else tty


def agy_terminal():
    """tty сессии Antigravity CLI: хук agy идет через sh -c и agentmeister agy-hook, терминал у кого-то из родителей.
    Без терминала это agy -p из скрипта, о нем не уведомляем."""
    from claude_proc import ps
    pid = os.getppid()
    for _ in range(8):
        tty = ps("tty", pid)
        if tty and "?" not in tty:
            return tty if tty.startswith("/dev/") else "/dev/" + tty
        try:
            pid = int(ps("ppid", pid) or 0)
        except ValueError:
            return None
        if pid <= 1:
            return None
    return None


def session_title(sid, path):
    import claude_search
    if not path or not os.path.isfile(path):
        return ""
    data = claude_search.update(sid, path)
    t = claude_search.title(sid, data) if data else ""
    return "" if t == "без названия" else t


def codex_terminal(sid):
    try:
        processes = subprocess.check_output(["/bin/ps", "-axo", "tty=,args="], text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    for line in processes.splitlines():
        fields = line.split(None, 2)
        if len(fields) == 3:
            tty, executable, args = fields
            if "?" not in tty and os.path.basename(executable) == "codex" and sid in args.split():
                return f"/dev/{tty}"
    return None


def codex_cli_session(path):
    if not isinstance(path, str) or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as f:
            entry = json.loads(f.readline(1 << 20))
        meta = entry["payload"]
        return entry.get("type") == "session_meta" and (
            meta.get("originator") == "codex-tui" or meta.get("source") == "cli")
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return False


def pending_tool(transcript, name, tail=262144):
    """input последнего вызова инструмента name в конце переписки: вопрос AskUserQuestion или план ExitPlanMode,
    который ждет ответа. None, если не нашелся."""
    if not isinstance(transcript, str) or not transcript:
        return None
    try:
        with open(transcript, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - tail))
            lines = f.read().split(b"\n")
    except OSError:
        return None
    needle = f'"{name}"'.encode()
    for line in reversed(lines):
        if needle not in line:
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        content = d.get("message", {}).get("content") if isinstance(d, dict) and d.get("type") == "assistant" else None
        for part in reversed(content if isinstance(content, list) else []):
            if isinstance(part, dict) and part.get("type") == "tool_use" and part.get("name") == name:
                inp = part.get("input")
                return inp if isinstance(inp, dict) else None
    return None


def pending_calls(transcript, tail=262144):
    """[(имя, input)] вызовов из последнего сообщения агента, на которые еще нет ответа, по порядку. Claude часто
    отправляет несколько вызовов сразу, каждый своей строкой с тем же id сообщения, а разрешение спрашивает по очереди."""
    if not isinstance(transcript, str) or not transcript:
        return []
    try:
        with open(transcript, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - tail))
            lines = f.read().split(b"\n")
    except OSError:
        return []
    answered, calls, last = set(), [], None
    for line in reversed(lines):
        if b'"tool_use"' not in line and b'"tool_result"' not in line:
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        message = d.get("message") if isinstance(d, dict) else None
        content = message.get("content") if isinstance(message, dict) else None
        for part in reversed(content if isinstance(content, list) else []):
            if not isinstance(part, dict):
                continue
            if part.get("type") == "tool_result":
                answered.add(part.get("tool_use_id"))
            elif part.get("type") == "tool_use" and isinstance(part.get("name"), str):
                if last and message.get("id") != last[0]:
                    return calls[::-1]
                last = (message.get("id"),)
                if part.get("id") not in answered:
                    inp = part.get("input")
                    calls.append((part["name"], inp if isinstance(inp, dict) else {}))
    return calls[::-1]


SUBAGENT_TOOLS = ("Agent", "Task")


def agent_id(payload):
    """Id агента, от которого пришел хук, или пусто: главный агент и Claude Code, который его не передает."""
    agent = payload.get("agent_id")
    return agent if isinstance(agent, str) else ""


def subagent_files(transcript):
    """Переписки субагентов, свежие первыми. Claude Code пишет их рядом с главной, в <сессия>/subagents/."""
    if not isinstance(transcript, str) or not transcript.endswith(".jsonl"):
        return []
    folder = os.path.join(transcript[: -len(".jsonl")], "subagents")
    try:
        files = [os.path.join(folder, n) for n in os.listdir(folder) if n.startswith("agent-") and n.endswith(".jsonl")]
        files.sort(key=os.path.getmtime, reverse=True)
    except OSError:
        return []
    return files[:8]


RUN_RE = re.compile(r"wf_[A-Za-z0-9_-]{1,61}")


def workflow_files(transcript, agent="", limit=24):
    """Переписки агентов workflow, свежие первыми, с agent только этого агента. Они лежат глубже обычных, в
    <сессия>/subagents/workflows/wf_<id>/. Папку пишет сессия, поэтому по ссылкам в ней не ходим."""
    if not isinstance(transcript, str) or not transcript.endswith(".jsonl"):
        return []
    root, found = transcript[: -len(".jsonl")], []

    def inside(path):
        with contextlib.suppress(OSError), os.scandir(path) as rows:
            return [(e.stat(follow_symlinks=False).st_mtime, e) for e in rows if not e.is_symlink()]
        return []

    steps = [root, os.path.join(root, "subagents"), os.path.join(root, "subagents", "workflows")]
    if any(os.path.islink(p) for p in steps):
        return []
    runs = [(at, e) for at, e in inside(steps[-1]) if RUN_RE.fullmatch(e.name) and e.is_dir(follow_symlinks=False)]
    for _, run in sorted(runs, key=lambda r: r[0], reverse=True)[:32]:
        found += [(at, e.path) for at, e in inside(run.path)
                  if e.name.startswith("agent-") and e.name.endswith(".jsonl") and e.is_file(follow_symlinks=False)
                  and agent in ("", e.name[len("agent-"):-len(".jsonl")])]
    return [path for _, path in sorted(found, reverse=True)[:limit]]


def workflow_agent(path):
    """(метка агента, имя workflow) по файлу его переписки. Имя лежит в названии скрипта: scripts/<имя>-<запуск>.js."""
    folder, file = os.path.split(path)
    run, name, label = os.path.basename(folder), "", ""
    with contextlib.suppress(OSError, ValueError, AttributeError):
        meta = os.path.join(folder, file[: -len(".jsonl")] + ".meta.json")
        if stat.S_ISREG(os.lstat(meta).st_mode):
            with open(meta, encoding="utf-8", errors="replace") as f:
                label = json.loads(f.read(65536)).get("description")
    with contextlib.suppress(OSError):
        scripts = os.path.join(folder, "..", "..", "..", "workflows", "scripts")
        name = next((n[: -len(f"-{run}.js")] for n in os.listdir(os.path.normpath(scripts)) if n.endswith(f"-{run}.js")), "")

    def short(text):
        return oneline("".join(c if c.isprintable() else " " for c in text[:400]), 32) if isinstance(text, str) else ""
    return short(label) or short(file[len("agent-"):-len(".jsonl")]), short(name) or "workflow"


def subagent_calls(transcript, tool=""):
    """Ожидающие вызовы в переписке субагента, с tool только этого инструмента. Субагентов может работать несколько:
    разрешения ждет тот, чья переписка менялась последней, ведь его вызов записан только что."""
    for path in subagent_files(transcript):
        calls = [c for c in pending_calls(path) if c[0] not in SUBAGENT_TOOLS and tool in ("", c[0])]
        if calls:
            return calls
    return []


def quiet(path, seconds=60):
    try:
        return time.time() - os.path.getmtime(path) > seconds
    except OSError:
        return True


def asked_calls(transcript, tool="", agent=""):
    """(вызовы, переписка агента workflow или None). Вызовы, о которых может быть запрос разрешения: первым тот, о котором
    Claude Code спрашивает сейчас, за ним остальные такие же. tool: инструмент из текста уведомления, пусто, если Claude Code
    его не назвал. agent: id агента, если хук его передал.
    Workflow идет в фоне, и в главной переписке его вызова нет. Если там кто-то ждет ответа, разрешение просит агент
    workflow, только когда главная давно молчит, а он только что записал свой вызов."""
    files = workflow_files(transcript, agent)
    own = [] if agent and files else own_calls(transcript, tool)
    if not own or quiet(transcript):
        for path in files:
            if own and quiet(path):
                break
            calls = [c for c in pending_calls(path) if tool in ("", c[0])]
            if calls:
                return calls, path
    return own, None


def own_calls(transcript, tool=""):
    """Вызовы главного агента. Если очередь дошла до вызова субагента, разрешение просит инструмент внутри него."""
    calls = pending_calls(transcript)
    for i, (name, _) in enumerate(calls):
        if name in SUBAGENT_TOOLS:
            inner = subagent_calls(transcript, tool)
            if inner:
                return inner
        elif tool in ("", name):
            return [c for c in calls[i:] if c[0] not in SUBAGENT_TOOLS and tool in ("", c[0])]
    return []


def unanswered(transcript, tool, agent=""):
    """Есть ли еще вызов этого инструмента без ответа, в главной переписке или у субагента. Без переписки считаем, что есть.
    agent: id агента, если хук его передал: запрос агента workflow ищется только в его переписке. Нет id значит, что просит
    главный агент, и в workflow смотреть незачем: там почти всегда кто-то ждет свою команду, и отвеченный запрос
    казался бы открытым."""
    if not isinstance(transcript, str) or not os.path.isfile(transcript):
        return True
    files = (agent and workflow_files(transcript, agent)) or [transcript, *subagent_files(transcript)]
    return any(name == tool for path in files for name, _ in pending_calls(path))


def describe_call(name, inp, full=False):
    """Что именно Claude просит разрешить: команда, файл, адрес. Похожее на ключи и пароли скрыто, как в Telegram.
    Для баннера одна строка, для ленты Tossling и ntfy Markdown с блоком кода."""
    import telegram_approve
    body, note, _ = telegram_approve.render(name, inp)
    if not body or body == "{}":
        return name
    if not full:
        return f"{name}: {body}" + (f" — {note}" if note else "")
    fence = "```"
    while fence in body:
        fence += "`"
    return f"**{name}**" + (f" — {note}" if note else "") + f"\n{fence}\n{body}\n{fence}"


def questions(transcript):
    """Вопросы AskUserQuestion, которые ждут ответа: [(вопрос, [(вариант, пояснение)], несколько ли)]."""
    inp = pending_tool(transcript, "AskUserQuestion") or {}
    out = []
    for q in inp.get("questions") or []:
        if not (isinstance(q, dict) and isinstance(q.get("question"), str) and q["question"].strip()):
            continue
        options = [(o["label"].strip(), o.get("description").strip() if isinstance(o.get("description"), str) else "")
                   for o in q.get("options") or [] if isinstance(o, dict) and isinstance(o.get("label"), str) and o["label"].strip()]
        out.append((q["question"].strip(), options, q.get("multiSelect") is True))
    return out


def pending_question(transcript, tail=262144):
    """Вопрос AskUserQuestion для баннера и короткого пуша: первый вопрос и его варианты через косую черту, если
    вопросов несколько, сколько еще. None, если не нашелся."""
    qs = questions(transcript)
    if not qs:
        return None
    text, options, _ = qs[0]
    if options:
        text += " " + " / ".join(label for label, _ in options)
    more = len(qs) - 1
    return text + (tr(f" (и еще {more})", f" (+{more} more)") if more else "")


def question_details(transcript):
    """Все вопросы AskUserQuestion с вариантами ответа, Markdown для ленты Tossling и ntfy."""
    blocks = []
    for text, options, multi in questions(transcript):
        lines = [f"**{text}**" + (tr(" _(можно несколько)_", " _(pick any)_") if multi else "")]
        lines += [f"{i}. {label}" + (f" — {desc}" if desc else "") for i, (label, desc) in enumerate(options, 1)]
        blocks.append("\n".join(lines))
    return "\n\n".join(blocks) or None


def pending_plan(transcript):
    """План ExitPlanMode, который ждет одобрения."""
    plan = (pending_tool(transcript, "ExitPlanMode") or {}).get("plan")
    return plan.strip() if isinstance(plan, str) and plan.strip() else None


def duration(seconds):
    m, sec = divmod(seconds, 60)
    return tr(f"{m} мин {sec} с", f"{m}m {sec}s") if seconds >= 60 else tr(f"{seconds} с", f"{seconds}s")


AGENT_NAMES = {"claude": "Claude", "codex": "Codex", "agy": "Antigravity", "ori": "Ori Code"}


def remote_message(event):
    """Заголовок и текст уведомления о событии другого Mac. None: короткий ход, о таком не уведомляем и здесь."""
    kind, body, waits = event.get("kind"), plain(event.get("text")), session_signals.clean(event.get("waits"), 120)
    agent = AGENT_NAMES.get(event.get("agent"), "Claude")
    if kind == "approval":
        ask = event.get("ask")
        if ask == "question":
            return tr("Нужен ответ", "Answer needed"), body or tr(f"{agent} задаёт вопрос", f"{agent} has a question")
        if ask == "plan":
            return tr("Нужно одобрить план", "Plan needs approval"), body or tr(f"{agent} предлагает план", f"{agent} proposes a plan")
        return (tr("Нужно разрешение", "Permission needed"),
                oneline(event.get("text")) or tr(f"{agent} ждёт разрешения", f"{agent} is waiting for permission"))
    if kind == "waiting":
        return tr("Ждёт тебя", "Waiting for you"), body or tr(f"{agent} ждёт ответа", f"{agent} is waiting for your reply")
    if kind == "done":
        took = event.get("took")
        if not isinstance(took, int) or isinstance(took, bool):
            return tr("Готово", "Done"), body or tr("Ход закончен", "Turn finished")
        if took < after():
            return None
        if waits:
            return turn_finished(waits), body or tr("Ход закончен", "Turn finished")
        return tr(f"Готово за {duration(took)}", f"Done in {duration(took)}"), body or tr("Ход закончен", "Turn finished")
    return None


def remote():
    """agentmeister notify remote: событие агента на другом Mac, JSON на stdin. Зовет приложение, которое его слушает."""
    try:
        event = json.load(sys.stdin)
    except ValueError:
        return 2
    if not isinstance(event, dict) or not PHONE_ID_RE.fullmatch(str(event.get("macId"))):
        return 2
    event = {k: v for k, v in event.items() if isinstance(v, (str, int))}
    for key in ("mac", "title", "project", "text"):
        event[key] = str(event.get(key) or "")
    if not enabled():
        return 0
    what = remote_message(event)
    if not what:
        return 0
    head, body = what
    mac, tab = event["macId"], str(event.get("tab") or "").lower()
    tab = tab if UUID_RE.match(tab) else ""
    where = " · ".join(oneline(p, 60) for p in (event["mac"], event["project"]) if p)
    title = f"{where}: {head}" if where else head
    subtitle = oneline(event["title"], 120)
    sound = "ask" if event.get("kind") == "approval" else "done"
    if not ensure_app(background=True):
        result = fallback_post(title, subtitle, body, event=sound)
    else:
        cm = cm_path()
        click = " ".join(shlex.quote(a) for a in [cm, "focus", "mac", mac] + ([tab] if tab else [])) if cm else None
        result = post(title, subtitle, body, f"mac-{mac}-{tab}", click, event=sound)
    if result != "ok":
        log_error(result)
        return 1
    return 0


def message_for(payload, st, codex=False, text=plain):
    """Что случилось и текст уведомления. text сжимает текст для баннера (plain) или оставляет полным для ленты
    на телефоне (full_text)."""
    event = payload.get("hook_event_name")
    if event == "Stop":
        started = st.get("prompt_at")
        if st.get("waits"):
            # сессия проснется сама: это еще не "готово", о нем скажем, когда ждать станет нечего
            return waiting_message(payload, st, text)
        if not started or time.time() - started < after():
            return None
        took = duration(int(time.time() - started))
        return (tr(f"Готово за {took}", f"Done in {took}"),
                text(payload.get("last_assistant_message")) or tr("Ход закончен", "Turn finished"))
    if codex and event == "PermissionRequest":
        return (tr("Нужно разрешение", "Permission needed"),
                text(payload.get("tool_name")) or tr("Codex ждет разрешения", "Codex is waiting for permission"))
    failed = session_signals.failure(payload, time.time())
    if not failed and payload.get("notification_type") == "idle_prompt":
        # ход оборвался, пока вкладка была перед тобой: напоминание через минуту называет ту же причину
        failed = session_signals.failed({"sessionId": payload.get("session_id"), "status": "idle"})
    if failed:
        return session_signals.message(failed)
    if event != "Notification":
        return None
    kind, msg = payload.get("notification_type"), payload.get("message") or ""
    if kind == "quota_auto_resume_fired":
        # не только в час сброса: лимит могли поднять или сменить модель
        return tr("Claude продолжил работу", "Claude is back to work"), tr("Лимит больше не мешает", "The usage limit is no longer in the way")
    if kind == "permission_prompt":
        m = re.search(r"permission to use (.+?)\.?$", msg)
        tool = m.group(1) if m else ""
        transcript = payload.get("transcript_path")
        full = text is full_text
        # Claude Code бывает пишет просто "Claude needs your permission", без инструмента: тогда он берется из
        # ожидающего вызова в переписке
        calls, source = asked_calls(transcript, tool, agent_id(payload))
        tool = tool or (calls[0][0] if calls else "")
        # вопрос и план Claude Code тоже проводит через запрос разрешения на инструмент, но это не разрешение
        # в ленту Tossling и ntfy (text=full_text) уходят все вопросы с вариантами и сам план, в баннер коротко
        if tool == "AskUserQuestion":
            body = question_details(transcript) if full else pending_question(transcript)
            return tr("Нужен ответ", "Answer needed"), text(body or "") or tr("Claude задаёт вопрос", "Claude has a question")
        if tool == "ExitPlanMode":
            plan = pending_plan(transcript) if full else None
            return tr("Нужно одобрить план", "Plan needs approval"), text(plan or "") or tr("Claude предлагает план", "Claude proposes a plan")
        if calls:
            # в баннере команду не чистим от Markdown, как остальной текст: _ и | в ней значимы
            said = describe_call(*calls[0], full=full)
            more = tr(" (показано не целиком)", " (shown in part)") if "•••" in said else ""
            more += tr(f" (и еще {len(calls) - 1})", f" (+{len(calls) - 1} more)") if len(calls) > 1 else ""
            if source:
                # фоновый агент: кто просит, по самой команде не понять
                label, flow = workflow_agent(source)
                if full:
                    label, flow = (f"`{t.replace('`', chr(39))}`" for t in (label, flow))
                    said = tr(f"Агент {label} из {flow} просит разрешить:", f"Agent {label} from {flow} asks to allow:") + "\n\n" + said
                else:
                    said = tr(f"Агент {label} из {flow} просит разрешить ", f"Agent {label} from {flow} asks to allow ") + said
            if full:
                return tr("Нужно разрешение", "Permission needed"), text(said + ("\n\n" + more.strip() if more else ""))
            return tr("Нужно разрешение", "Permission needed"), oneline(said, 180 - len(more)) + more
        return tr("Нужно разрешение", "Permission needed"), (tool or text(msg))
    if kind in ("elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"):
        return tr("Нужен ответ", "Answer needed"), text(msg) or tr("Claude задаёт вопрос", "Claude has a question")
    if kind == "idle_prompt" and st.get("waits"):
        # ход разбудила сама сессия, коротких таких бывает много: человек от них ничего не ждет
        return None if st.get("own") else (turn_finished(st["waits"]), text(st.get("last") or "") or tr("Ход закончен", "Turn finished"))
    if kind == "idle_prompt":
        return (tr("Ждёт тебя", "Waiting for you"),
                text(st.get("last") or "") or tr("Claude ждёт ответа", "Claude is waiting for your reply"))
    return None


def turn_finished(waits):
    return tr(f"Ход закончен, {waits}", f"Turn finished, {waits}")


def waiting_message(payload, st, text):
    """Ход закончен, но сессия ждет фоновую работу или своего расписания. Порог тот же, что у готового ответа, только
    считается этот ход, а не вся цепочка. На одну просьбу человека об ожидании говорим один раз: дальше сессия может
    просыпаться хоть каждые пять минут."""
    started = st.get("turn_at")
    if st.get("told") or not started or time.time() - started < after():
        return None
    return turn_finished(st["waits"]), text(payload.get("last_assistant_message")) or tr("Ход закончен", "Turn finished")


def remember_waits(st, payload):
    """Чего сессия ждет после этого хода. Пока ждать есть чего, цепочка ее ходов считается одной работой: "готово" приходит
    в конце и называет время от запроса человека."""
    st.pop("waits", None)
    st.pop("keys", None)
    try:
        found = session_signals.waits(payload, time.time())
        words = session_signals.waiting_for(found) if found else ""
    except Exception:
        return
    if words:
        st.update(waits=words, keys=[c["key"] for c in found["crons"] if c["key"]])


# Запросы, о которых Remote Control сам присылает push в приложение Claude, если в /config включено
# «Push when actions required» (inputNeededNotifEnabled): запрос разрешения и вопрос, ждущий ответа.
NATIVE_PUSH = {"permission_prompt", "elicitation_dialog", "elicitation_url_dialog"}


def native_push(payload):
    """Claude Code сам пришлет push на телефон об этом событии: сессия сейчас подключена к Remote Control
    (CLAUDE_CODE_BRIDGE_SESSION_ID есть в окружении хука) и включен push о запросах. Тогда наш push лишний."""
    if not os.environ.get("CLAUDE_CODE_BRIDGE_SESSION_ID"):
        return False
    if payload.get("hook_event_name") != "Notification" or payload.get("notification_type") not in NATIVE_PUSH:
        return False
    import claude_settings
    return claude_settings.setting("inputNeededNotifEnabled", payload.get("cwd")) is True


def approval_pending(payload, sid, later=False):
    """Запрос разрешения уже ушел в Telegram с кнопками (approve-hook): второе сообщение о нем там не нужно. later: ты
    только что отошел от Mac, и кнопки может прислать хук, который этого ждал."""
    import telegram_approve
    if payload.get("hook_event_name") == "PermissionRequest":
        # хук Codex не ждет, пока ты отойдешь: он уступил диалогу на Mac
        return not later and codex_asked(payload, sid)
    # хук мог ждать, пока ты отойдешь, а ты уже отошел: кнопки он пришлет сам, на несколько секунд позже
    return (payload.get("notification_type") == "permission_prompt"
            and (telegram_approve.pending_for(sid) or telegram_approve.pending_for(sid, later=True) and presence.away()))


# сколько ждать сообщения с кнопками от approve-hook Codex
CODEX_ASK_WAIT = 10


def codex_asked(payload, sid):
    """То же для Codex. Его approve-hook и notify-hook стартуют одновременно, поэтому сообщения с кнопками надо подождать.
    Его не будет, если хука нет (setup давно не запускали), ему не дали доверия в /hooks или Telegram не ответил: тогда
    уходит обычное уведомление."""
    import codex_harness
    import telegram_approve
    if not telegram_approve.wanted(payload) or not codex_harness.configured_hooks("approve-hook"):
        return False
    deadline = time.monotonic() + CODEX_ASK_WAIT
    while not telegram_approve.pending_for(sid):
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.3)
    return True


def signal_tab_done(tab):
    """Claude закончил ход во вкладке приложения: вкладка в фоне покажет звонок, выбранная его не покажет."""
    if not tab:
        return
    try:
        subprocess.run(["/usr/bin/notifyutil", "-p", "com.agentmeister.tab.complete." + tab],
                       capture_output=True, timeout=2)
    except (OSError, subprocess.TimeoutExpired):
        pass


# id сессии Ori Code: ses_ и строчные буквы с цифрами (свои вкладки задают ses_am…)
ORI_SID = re.compile(r"ses_[a-z0-9]{4,64}")


def hook(codex=False, agy=False, ori=False, payload=None):
    """ori: событие от наблюдателя Ori Code (ori_harness watch), payload он передает сам, а не через stdin."""
    # claude -p, который запускает /ask: он отвечает другому Claude, а не человеку, уведомлять не о чем
    if os.environ.get("MNRH_CHILD") == "1":
        return 0
    if payload is None:
        try:
            payload = json.load(sys.stdin)
        except ValueError:
            return 0
    if not isinstance(payload, dict):
        return 0
    sid = payload.get("session_id") or ""
    if not isinstance(sid, str) or not (ORI_SID if ori else UUID_RE).fullmatch(sid):
        return 0
    if not codex and not agy and not ori:
        # заметки Heads up от Claude Code: снять новые, пока помним, чья это сессия (agentmeister headsup)
        try:
            import headsup
            headsup.from_hook(payload)
        except Exception:
            pass
    event = payload.get("hook_event_name")
    if not codex and not agy and not ori:
        # раньше звонка: по нему приложение сразу читает запись
        try:
            session_signals.note(payload)
        except Exception:
            pass
    # ошибка субагента ход сессии не обрывает
    if event == "StopFailure" and (codex or agy or ori or payload.get("agent_id")):
        return 0
    if event in ("Stop", "StopFailure") and not codex and not agy:  # и Ori: звонок на его вкладке, как у Claude
        # звонок на вкладке приложения не зависит от баннера: его нет, когда уведомления выключены или ход короткий
        signal_tab_done(app_tab())
    if not enabled():
        return 0
    st = load_state(sid)
    if event == "UserPromptSubmit":
        had, now = st.get("notified") or st.get("shown"), time.time()
        if st.get("waits") and st.get("prompt_at") and session_signals.own_prompt(payload.get("prompt"), st.get("keys") or []):
            # сессию разбудила ее же работа: ход новый, а просьба человека прежняя, и баннер о ней остается. Запрос или
            # обрыв прежнего хода телефону уже не нужны
            kept = ("prompt_at", "waits", "keys", "last", "told") + (() if st.get("ask") else ("phone",))
            save_state(sid, {**{k: st[k] for k in kept if st.get(k)}, "turn_at": now, "own": True, "shown": bool(had)})
            return 0
        save_state(sid, {"prompt_at": now, "turn_at": now})
        if had and os.path.exists(AGENT.bin):
            launch(["remove", "--id", sid])
        prune_states()
        return 0
    if event == "Stop":
        before = dict(st)
        if not codex and not agy and not ori:
            remember_waits(st, payload)
        # ход закончен: запрос, который ждал, пока ты отойдешь от Mac, на телефон уже не нужен. Сообщение о том, чего ждет
        # сессия, в силе, пока ждать есть чего
        if st.pop("ask", None) or not (st.get("waits") and st.get("told")):
            st.pop("phone", None)
        if not codex and payload.get("last_assistant_message"):
            st["last"] = payload["last_assistant_message"][:FULL_BYTES * 2]
        if st != before:
            save_state(sid, st)
    # "Ждет тебя" нужно только там, где об этом ходе еще не сказали. Mac и телефон отмечаются отдельно: баннер на Mac не
    # значит, что сообщение дошло до телефона
    idle = payload.get("notification_type") == "idle_prompt"
    on_mac, on_phone = not (idle and st.get("notified")), not (idle and st.get("phone"))
    what = message_for(payload, st, codex) if on_mac or on_phone and channels.any_on() else None
    if not what:
        return 0
    tab = app_tab()
    if ori:
        # Ori Code из обычного терминала: щелчок по уведомлению ведет в iTerm2, если сессия там
        tty = "app:" + tab if tab else iterm_session()
    else:
        tty = "app:" + tab if tab else codex_terminal(sid) if codex else agy_terminal() if agy else own_terminal()
    transcript = payload.get("transcript_path")
    if not tty and agy:
        return 0
    if not tty and not ori:
        # без tty это может быть codex exec или claude -p: уведомляем только об интерактивной сессии
        from claude_proc import interactive_session
        if not (codex_cli_session(transcript) if codex else interactive_session(sid)):
            return 0
        # в песочнице proxy ps не работает и tty пустой: сессию iTerm2 узнаем по ее id из окружения
        tty = iterm_session()
    bundle = os.environ.get("__CFBundleIdentifier", "")
    if tab:
        bundle = APP_BUNDLE
    elif tty.startswith("iterm:"):
        bundle = ITERM_BUNDLE
    elif (codex or agy or ori) and tty and bundle not in TERMINALS:
        front = front_bundle()
        bundle = front if front in TERMINALS else ""
    # об ожидании сказано: на эту просьбу человека больше не говорим, даже если фоновая команда разбудит сессию без
    # события UserPromptSubmit
    said = {"told": True} if st.get("waits") and (idle or event == "Stop") else {}
    head, body = what
    agent = "Codex" if codex else "Antigravity" if agy else "Ori Code" if ori else "Claude Code"
    cwd = payload.get("cwd") or ""
    project = "~" if cwd.rstrip("/") == HOME else os.path.basename(cwd.rstrip("/")) or agent
    title = None
    # каналы раньше баннера: их ведет отдельный процесс, и проверка вкладки или баннер его уже не задержат
    if on_phone and not native_push(payload) and channels.any_on():
        title = notice_title(payload, codex or agy, ori)
        long = message_for(payload, st, codex, text=full_text)
        msg = channels.Message(agent, head, project if cwd else "", title, body, urgent=event != "Stop" and payload.get("notification_type") != "quota_auto_resume_fired",
                               full=long[1] if long else "")
        job = {"id": secrets.token_hex(8), "agent": "codex" if codex else "agy" if agy else "ori" if ori else "claude",
               "payload": {k: payload.get(k) for k in DELIVERY_KEYS}, "prompt_at": st.get("prompt_at"), "msg": msg._asdict()}
        if mark(sid, st.get("prompt_at"), phone=job["id"], ask=is_ask(payload), **said):
            start_delivery(job)
    if not on_mac or tty and watching(bundle, tty):
        return 0
    if title is None:
        title = notice_title(payload, codex or agy, ori)
    sound = "ask" if is_question(payload) else "done"
    if sound == "ask" and tab:
        # вкладку озвучивает и приложение: второй звук об одном вопросе не нужен
        if sounds.app_played(tab):
            sound = None
    if ensure_app(background=True):
        cm = cm_path()
        click = f"{shlex.quote(cm)} focus {shlex.quote(tty)} {shlex.quote(bundle)}" if cm and tty and bundle else None
        if click and tab:
            click += f" {shlex.quote(sid)}"
        result = post(f"{project}: {head}", title, body, sid, click, event=sound)
    else:
        result = fallback_post(f"{project}: {head}", title, body, event=sound)
    if result == "ok":
        if sound == "ask" and tab and sounds.chosen("ask"):
            sounds.stamp(tab)
        mark(sid, st.get("prompt_at"), notified=True, **said)
    else:
        log_error(result)
    return 0


def notice_title(payload, untitled, ori):
    """Название сессии для уведомления: у Ori Code оно приходит с событием, у Codex и Antigravity его нет."""
    if untitled:
        return ""
    return (payload.get("title") or "") if ori else session_title(payload.get("session_id"), payload.get("transcript_path"))


def mark(sid, prompt_at, **values):
    """Отметить в состоянии сессии: notified, если показан баннер на Mac, phone с номером сообщения для телефона. False,
    если за это время начался новый запрос: его состояние прежним не затираем."""
    current = load_state(sid)
    if current.get("prompt_at") != prompt_at:
        return False
    save_state(sid, dict(current, **values))
    return True


# что из события нужно процессу отправки
DELIVERY_KEYS = ("session_id", "hook_event_name", "notification_type", "cwd", "transcript_path", "tool_name")


def start_delivery(job):
    """Отдать отправку в каналы отдельному процессу. Хук Claude Code живет 10 секунд, хук Antigravity держит ход, а канал,
    который не отвечает, ждут дольше: он съел бы остальные каналы вместе со своей ошибкой."""
    try:
        child = subprocess.Popen([sys.executable, os.path.abspath(__file__), "deliver"], stdin=subprocess.PIPE,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, cwd="/")
        with child.stdin:
            child.stdin.write(json.dumps(job).encode())
    except OSError as exc:
        log_error(f"deliver: {exc}")
        deliver(job)


def deliver(job):
    """Процесс отправки: разослать сообщение в каналы, которым оно нужно сейчас. Каналы в режиме away, если ты за Mac,
    ждут: человек мог уйти сразу после запроса, и второго уведомления о нем не будет."""
    payload, msg = job["payload"], channels.Message(**job["msg"])
    sid = payload["session_id"]
    later = []
    sent = send_to(channels.targets(lambda: approval_pending(payload, sid), later), msg)
    if later and left_mac(job):
        waiting = {ch.name for ch in later}
        now = channels.targets(lambda: approval_pending(payload, sid, later=True))
        sent = send_to([ch for ch in now if ch.name in waiting], msg) or sent
    if not sent and load_state(sid).get("phone") == job.get("id"):
        # никуда не дошло: "Ждет тебя" через минуту попробует снова
        mark(sid, job.get("prompt_at"), phone=None)


# Сколько секунд ждать, пока ты отойдешь от Mac. Запрос держит агента, о нем надо узнать и через полчаса. О готовом ходе
# пишем, только если ты ушел сразу: порог "не за Mac" и еще минута. Позже ты уже видел его на Mac.
ASK_WAIT = 1800
LEFT_SOON = 60
AWAY_STEP = 10
ASKS = {"permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input", *session_signals.WAITS}


def is_ask(payload):
    """Агент ждет ответа на запрос или вопрос или остановлен ошибкой, а не просто закончил ход."""
    return payload.get("hook_event_name") in ("PermissionRequest", "StopFailure") or payload.get("notification_type") in ASKS


def is_question(payload):
    """Агент ждет решения: вопрос, разрешение или план. Обрыв хода и лимит сюда не входят, у них звук конца хода."""
    return is_ask(payload) and payload.get("hook_event_name") != "StopFailure" and \
        payload.get("notification_type") not in session_signals.WAITS


def left_mac(job):
    """Дождаться, пока ты отойдешь от Mac. False, если за это время сообщение стало не нужно."""
    soon = presence.away_after() + LEFT_SOON
    deadline = time.time() + (max(ASK_WAIT, soon) if is_ask(job["payload"]) else soon)
    size = None
    while True:
        time.sleep(AWAY_STEP)
        if time.time() > deadline or not still_waiting(job):
            return False
        if job["agent"] == "codex" and is_ask(job["payload"]):
            # статуса сессии у Codex нет, но пока он ждет разрешения, переписка не растет
            grown = file_size(job["payload"].get("transcript_path"))
            if size is not None and grown != size:
                return False
            size = grown
        if presence.away():
            return True


def file_size(path):
    try:
        return os.path.getsize(path or "")
    except OSError:
        return 0


def still_waiting(job):
    """Сессия еще ждет тебя: не было нового запроса или другого сообщения, а на вопрос не ответили на Mac."""
    payload = job["payload"]
    if load_state(payload["session_id"]).get("phone") != job["id"]:
        return False
    if job["agent"] != "claude":
        return True
    import telegram_approve
    status = telegram_approve.session_status(payload["session_id"])
    if payload.get("notification_type") == "permission_prompt":
        return status == "waiting"
    # None: сессию закрыли. После обрыва busy бывает и у сессии, которая ждет сброса лимита, а новый запрос виден выше
    if payload.get("hook_event_name") == "StopFailure":
        return status is not None
    return status is not None and not (is_ask(payload) and status == "busy")


def send_to(chans, msg):
    """Отправить во все каналы сразу, чтобы зависший не задерживал остальные. True, если дошло хотя бы в один."""
    def attempt(ch):
        try:
            ch.send(msg)
        except Exception as e:  # сбой одного канала не отменяет остальные и отметку об отправке
            return e
        return None

    if not chans:
        return False
    sent = False
    with ThreadPoolExecutor(len(chans)) as pool:
        # итоги записываются отсюда по одному, а не из потоков: файл ошибок общий
        for ch, error in zip(chans, pool.map(attempt, chans)):
            if error is None:
                sent = True
            else:
                log_error(f"{ch.name}: {error}")
            channels.record(ch.name, error)
    return sent


def log_error(text):
    if os.path.islink(STATE):
        return
    os.makedirs(STATE, exist_ok=True)
    # на месте журнала сессия могла оставить ссылку на чужой файл
    with contextlib.suppress(OSError), \
            open(os.open(os.path.join(STATE, "errors.log"), os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600), "a") as f:
        f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {text}\n")


def cm_path():
    from mnrhlib import CM
    return CM if os.access(CM, os.X_OK) else None


def status():
    on = enabled()
    print(tr(f"Уведомления: {'включены' if on else 'выключены'}; о готовом ответе — если ход дольше {after()} с; "
             f"звук {sound_label(sounds.chosen('done'))}",
             f"Notifications: {'on' if on else 'off'}; done replies only if the turn took over {after()}s; "
             f"sound {sound_label(sounds.chosen('done'))}"))
    print(tr(f"Приложение: {tilde(AGENT.app)}", f"App: {tilde(AGENT.app)}") + (
        "" if os.path.exists(AGENT.bin) else tr(" (соберётся при первом уведомлении)", " (builds on the first notification)")))
    import claude_settings
    rows = claude_settings.rows("notify-hook")
    try:
        lost = claude_settings.missing(claude_settings.load(), rows)
    except (OSError, ValueError):
        lost = rows
    have = [r[0] for r in rows if r not in lost]
    print(tr("Хуки Claude Code: ", "Claude Code hooks: ") + (
        ", ".join(have) if have else tr("не стоят — agentmeister setup", "not installed, agentmeister setup")))
    from codex_harness import NOTIFY_EVENTS, configured_hooks
    count = configured_hooks("notify-hook")
    print(tr(f"Хуки Codex, настроено {count if count is not None else '?'} из {len(NOTIFY_EVENTS)}. "
             "Проверь доверие в /hooks или запусти agentmeister --harness codex setup.",
             f"Codex hooks: {count if count is not None else '?'} of {len(NOTIFY_EVENTS)} set up. "
             "Check trust in /hooks or run agentmeister --harness codex setup."))
    print(tr(f"Не за Mac: экран заблокирован или {presence.away_after()} с без мыши и клавиатуры, "
             "общее для всех каналов на телефон",
             f"Away: the screen is locked or {presence.away_after()}s without mouse and keyboard, "
             "shared by all phone channels"))
    print(telegram.describe())
    if telegram.configured():
        import telegram_approve
        print(telegram_approve.describe())
    if claude_settings.setting("inputNeededNotifEnabled", os.getcwd()) is True:
        print(tr("Remote Control: в сессии с /remote-control о запросах разрешения и вопросах на телефон пишет сам "
                 "Claude (Push when actions required), в каналы на телефон они не дублируются",
                 "Remote Control: in a session with /remote-control, Claude itself pushes permission requests and "
                 "questions to the phone (Push when actions required), so phone channels don't repeat them"))
    print(tossling_describe())
    print(ntfy_channel.describe())
    print(bark_channel.describe())
    print(gotify_channel.describe())
    print(webhook_channel.describe())
    print(pushover_channel.describe())
    print(apprise_channel.describe())


def tossling_describe():
    import remote_approve
    if remote_approve.phone_push():
        return tossling_describe_base() + tr(" · молчит: уведомления идут в приложение Agentmeister на телефоне",
                                             " · quiet: notifications go to the Agentmeister phone app")
    return tossling_describe_base()


def tossling_describe_base():
    if not ntfy_alert.configured():
        return tr(f"Tossling: не найден на этом Mac или не подключен к серверу, {ntfy_alert.INSTALL_DOCS}",
                  f"Tossling: not installed on this Mac or not connected to a server, {ntfy_alert.INSTALL_DOCS}")
    when = {"off": tr("выключен, agentmeister notify tossling away", "off, agentmeister notify tossling away"),
            "away": tr("когда ты не за Mac", "when you are away"), "always": tr("всегда", "always")}[ntfy_alert.phone_mode()]
    server = ntfy_alert.endpoint()[0]
    src = tr("адрес задан вручную", "address set by hand") if ntfy_alert.source() == "manual" \
        else tr("настройки tossling на этом Mac", "settings of tossling on this Mac")
    body = tr("только заголовок", "title only") if ntfy_alert.body_mode() == "title" else tr("полный текст", "full text")
    return f"Tossling: {when}, {server}, {tr('канал', 'topic')} {ntfy_alert.AGENTMEISTER_TOPIC}, {body}, {src}"


def test():
    if not ensure_app():
        print(tr("Не собрал приложение уведомлений: нужен swiftc из Xcode Command Line Tools",
                 "Couldn't build the notification app: it needs swiftc from Xcode Command Line Tools"))
        return 1
    tty = os.ttyname(0) if os.isatty(0) else ""
    bundle = os.environ.get("__CFBundleIdentifier", "")
    cm = cm_path()
    click = f"{shlex.quote(cm)} focus {shlex.quote(tty)} {shlex.quote(bundle)}" if cm and tty else None
    print(tr("Отправляю пробное уведомление. В первый раз macOS спросит, можно ли agentmeister Notify их показывать — разреши.",
             "Sending a test notification. The first time macOS asks whether agentmeister Notify may show them, allow it."))
    r = post(tr("agentmeister: пробное уведомление", "agentmeister: test notification"), "Claude Code",
             tr("Нажми, чтобы вернуться в эту вкладку", "Click to return to this tab"),
             "00000000-0000-0000-0000-000000000000", click, wait=True)
    if r == "ok":
        print(tr("Центр уведомлений macOS принял уведомление.", "macOS Notification Center accepted the notification."))
        return 0
    if r.startswith("denied"):
        print(tr(f"✗ macOS не разрешает уведомления: {settings_path('settings', 'notifications')} → agentmeister Notify → "
                 f"{settings_name('allow')}",
                 f"✗ macOS doesn't allow notifications: {settings_path('settings', 'notifications')} → agentmeister Notify → "
                 f"{settings_name('allow')}"))
    else:
        print(tr(f"✗ не получилось: {r}", f"✗ failed: {r}"))
    return 1


def phone(rest):
    """agentmeister notify tossling (и старое имя phone): канал agentmeister на сервере Tossling."""
    value = rest[0] if rest else ""
    topic = ntfy_alert.AGENTMEISTER_TOPIC
    if value in ("on", "away", "always", "off") and len(rest) == 1:
        if value != "off" and not ntfy_alert.configured():
            print(tr(f"Tossling на этом Mac не найден или не подключен к серверу, уведомления уходят через него. "
                     f"Как поставить: {ntfy_alert.INSTALL_DOCS}. Свой сервер без приложения: "
                     f"agentmeister notify tossling server <url> и token",
                     f"Tossling isn't installed on this Mac or isn't connected to a server, notifications go through it. "
                     f"How to install: {ntfy_alert.INSTALL_DOCS}. Your own server without the app: "
                     f"agentmeister notify tossling server <url> and token"))
            return 1
        ntfy_alert.set_mode("away" if value == "on" else value)
        print(tossling_describe())
        if value != "off":
            print(tr(f"На телефоне Tossling, Уведомления, плюс, канал {topic}",
                     f"On the phone Tossling, Notifications, plus, channel {topic}"))
        return 0
    if value == "body" and len(rest) == 2 and rest[1] in ntfy_alert.BODIES:
        write_config(notify_tossling_body=rest[1])
        print(tossling_describe())
        return 0
    if value == "server" and len(rest) == 2:
        url = rest[1].rstrip("/")
        if url == "auto":
            write_config(notify_tossling_server=None)
        elif ntfy_channel.valid_server(url):
            write_config(notify_tossling_server=url)
        else:
            print(tr(f"Не похоже на адрес сервера: {url}", f"Not a server address: {url}"))
            return 2
        print(tossling_describe())
        if url != "auto" and not ntfy_alert.configured():
            print(tr(f"Нужен токен публикации проекта ({ntfy_alert.PROJECTS_DOCS}): agentmeister notify tossling token",
                     f"A project publisher token is needed ({ntfy_alert.PROJECTS_DOCS}): agentmeister notify tossling token"))
        return 0
    if value == "token" and rest[1:] in ([], ["off"]):
        if rest[1:] == ["off"]:
            keychain.delete(ntfy_alert.KEYCHAIN_ACCOUNT)
        else:
            secret = keychain.read_secret(tr("Токен публикации (при вводе не виден): ", "Publisher token (hidden): "))
            if not secret:
                print(tr("Пусто, токен не менял", "Empty, token unchanged"))
                return 1
            if not keychain.save(ntfy_alert.KEYCHAIN_ACCOUNT, secret, "Agentmeister Tossling"):
                print(tr("Не сохранил токен в Связку ключей", "Couldn't save the token to the keychain"))
                return 1
        print(tossling_describe())
        return 0
    if value == "test" and len(rest) == 1:
        try:
            ntfy_alert.publish(topic, tr("Сюда приходят уведомления от Claude Code и Codex.",
                                         "Claude Code and Codex notifications arrive here."),
                               title=tr("Agentmeister: проверка канала", "Agentmeister: channel check"))
        except ntfy_alert.AlertError as e:
            print(tr(f"Не отправил: {e}", f"Not sent: {e}"))
            return 1
        print(tr("Отправил пробное уведомление", "Sent a test notification"))
        return 0
    if value:
        print("agentmeister notify tossling away | always | off | test | body full|title | server <url>|auto | token [off]")
        return 2
    print(tossling_describe())
    return 0


def main():
    args = sys.argv[1:]
    cmd = args[0] if args else ""
    if cmd == "notify-hook":
        return hook(codex=args[1:] == ["--codex"], agy=args[1:] == ["--agy"])
    if cmd == "deliver":  # отправка в каналы, которую запустил хук
        try:
            deliver(json.load(sys.stdin))
        except Exception as exc:  # вывода у процесса нет, поэтому сбой виден только в errors.log
            log_error(f"deliver: {type(exc).__name__}: {exc}")
            return 1
        return 0
    if cmd == "build-app":  # фоновая сборка из хука
        return 0 if ensure_app() else 1
    if cmd == "focus":
        return focus(args[1] if len(args) > 1 else "", args[2] if len(args) > 2 else "",
                     args[3] if len(args) > 3 else "")
    rest = args[1:]
    if not rest or rest[0] in ("status",):
        status()
        return 0
    if rest[0] in ("-h", "--help"):
        usage()
        return 0
    if rest[0] in ("on", "off"):
        write_config(notify=rest[0])
        print(tr(f"Уведомления {'включены' if rest[0] == 'on' else 'выключены'}",
                 f"Notifications {'on' if rest[0] == 'on' else 'off'}"))
        return 0
    if rest[0] == "sound":
        code = sound_command(rest[1:])
        if code is not None:
            return code
    if rest[0] == "after" and len(rest) == 2 and rest[1].isdigit():
        write_config(notify_after=rest[1])
        print(tr(f"О готовом ответе — если ход шёл дольше {rest[1]} с",
                 f"Done replies only if the turn took over {rest[1]}s"))
        return 0
    if rest[0] == "away" and len(rest) <= 2:
        if len(rest) == 2:
            if not rest[1].isdigit():
                print(tr("agentmeister notify away <секунд без мыши и клавиатуры>",
                         "agentmeister notify away <seconds without mouse and keyboard>"))
                return 2
            presence.set_away_after(rest[1])
        print(tr(f"Не за Mac: экран заблокирован или {presence.away_after()} с без мыши и клавиатуры",
                 f"Away: the screen is locked or {presence.away_after()}s without mouse and keyboard"))
        return 0
    if rest[0] == "test":
        return test()
    if rest[0] == "remote":
        return remote()
    handlers = {"telegram": telegram.main, "tossling": phone, "phone": phone, "ntfy": ntfy_channel.main,
                "bark": bark_channel.main, "gotify": gotify_channel.main, "webhook": webhook_channel.main,
                "pushover": pushover_channel.main, "apprise": apprise_channel.main}
    if rest[0] in handlers:
        code = handlers[rest[0]](rest[1:])
        # удачная проверка или новые ключи снимают старую ошибку канала в окне настроек
        if code == 0 and rest[1:2] and rest[1] in ("test", "setup", "token", "auth", "forget", "server", "off"):
            channels.record("tossling" if rest[0] == "phone" else rest[0])
        return code
    usage()
    return 2


if __name__ == "__main__":
    sys.exit(main())

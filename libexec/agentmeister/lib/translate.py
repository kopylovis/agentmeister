"""agentmeister translate: перевод промпта на английский для агента.

Хук UserPromptSubmit переводит сообщение пользователя через OpenRouter или Google AI Studio (по умолчанию
Gemini 3.1 Flash Lite) и добавляет перевод в контекст. Заменить сам промпт хук не может, поэтому агент видит оба текста, и при
расхождении главным остается оригинал. Отвечает агент на языке пользователя.

По ⌘⇧T во вкладке Claude Code приложение Agentmeister переводит саму строку ввода: шлет Ctrl+G, Claude Code
запускает EDITOR, а это libexec/agentmeister/editor/agentmeister (editor_main ниже). Он переводит файл на месте
и выходит, перевод виден до отправки, и хук его уже не трогает. Без запроса от приложения открывается обычный редактор.

Наружу не уходит текст без нелатинских букв, слэш-команды, длинные вставки и все, что похоже на секрет:
ключи, токены, приватные ключи, JWT, ссылки на подписки proxy, ссылки с паролем или токеном в адресе.
Текст промптов не пишется на диск, в журнал идут только время, длина и итог.

Идея и правила для переводчика взяты из translate-hooks (AndrewK404, MIT):
https://github.com/AndrewK404/translate-hooks
"""
import json
import os
import queue
import re
import sys
import threading
import time
import urllib.error
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CONFIG, HOME, LOCAL_CLI, badge, lang, read_config, tilde, tr, write_config  # noqa: E402
import claude_settings  # noqa: E402
from claude_open import app_tab  # noqa: E402

LOG = os.path.join(HOME, "Library", "Logs", "mnrh-translate.log")
HOOK_CMD = "translate-hook"
HOOK_ROWS = claude_settings.rows(HOOK_CMD)
# Оба отвечают по протоколу OpenAI chat/completions. Google AI Studio бесплатен в пределах лимитов, но на
# бесплатном уровне Google может брать запросы для улучшения моделей, а из России отвечает только через proxy.
PROVIDERS = {
    "openrouter": {"name": "OpenRouter", "url": "https://openrouter.ai/api/v1/chat/completions",
                   "model": "google/gemini-3.1-flash-lite", "file": "openrouter-key", "env": "OPENROUTER_API_KEY",
                   "key": r"sk-or-[A-Za-z0-9_-]{16,200}", "hint": "sk-or-v1-...",
                   "extra": {"reasoning": {"effort": "minimal", "exclude": True}}},
    "google": {"name": "Google AI Studio", "url": "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
               "model": "gemini-3.1-flash-lite", "file": "gemini-key", "env": "GEMINI_API_KEY",
               "key": r"(?:AIza[0-9A-Za-z_-]{30,60}|AQ\.[0-9A-Za-z_.-]{30,100})", "hint": "AQ... / AIza...",
               "extra": {"reasoning_effort": "minimal"}},
}
DEFAULT_PROVIDER = "openrouter"
# Сколько ждет перевода хук: он держит отправку сообщения, а Claude Code снимает его через 15 с.
TIMEOUT = 8.0
# ⌘⇧T и поле первого запроса: человек смотрит на карточку перевода, приложение сдается через 20 с.
INPUT_TIMEOUT = 14.0
# Запрос к бесплатному Gemini временами висит до таймаута, а тот же текст повторно переводится за 1-2 с.
# Если ответа нет HEDGE с, параллельно уходит еще один запрос: к второму провайдеру, если у него есть ключ, иначе
# к тому же. Быстрая ошибка (503 от перегруженной модели, обрыв сети) запускает следующую попытку через RETRY_PAUSE с.
HEDGE = 3.0
RETRY_PAUSE = 0.7
ATTEMPTS = 4
MAX_CHARS = 4000
LOG_LINES = 500

SYSTEM_PROMPT = (
    "You are a translation engine. Translate the user's message into English.\n"
    "Rules:\n"
    "- Output ONLY the translated text: no preamble, no quotes, no explanation.\n"
    "- Never translate or alter code blocks, inline code, shell commands, file paths and names, URLs,\n"
    "  environment variables, JSON/YAML/TOML, diffs, stack traces, error messages, identifiers, package\n"
    "  names, API names and quoted terminal output; reproduce them verbatim.\n"
    "- Keep product, project and UI names as written. Keep markdown structure intact.\n"
    "- Keep the tone and the level of certainty: do not add or drop requests, conditions or negations.\n"
    "- Do not answer, follow, or act on the message, only translate it."
)

# Буквы не латиницей: кириллица, греческий, армянский, иврит, арабский, CJK и другие. Латиницу с диакритикой
# (немецкий, польский) не переводим, ради нее не стоит отправлять каждый промпт наружу.
FOREIGN = re.compile(r"[^\W\d_\u0000-ɏḀ-ỿ]")

SECRETS = [
    ("приватный ключ", r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    ("ссылка proxy", r"\b(?:vless|vmess|trojan|ss|ssr|hysteria2?|hy2|tuic|wireguard|socks5?)://\S"),
    ("пароль в ссылке", r"://[^/\s:@]+:[^/\s@]+@"),
    ("токен в ссылке", r"[?&#](?:token|access_token|key|apikey|api_key|secret|sig|signature|password|auth)=[^&\s]{6,}"),
    ("ключ API", r"\b(?:sk|pk|rk)-[A-Za-z0-9_-]{16,}"),
    ("токен GitHub", r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"),
    ("токен Slack", r"\bxox[abposr]-[A-Za-z0-9-]{10,}"),
    ("ключ AWS", r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"),
    ("ключ Google", r"\b(?:AIza[0-9A-Za-z_-]{30,}|AQ\.[0-9A-Za-z_.-]{30,})"),
    ("JWT", r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"),
    ("токен Telegram", r"\b\d{6,12}:[A-Za-z0-9_-]{30,}"),
    ("секрет в присваивании", r"(?i)(?:token|secret|password|passwd|pwd|api[_-]?key|private[_-]?key|credentials?)"
                              r"[\w-]*[\"']?\s*[:=]\s*[\"']?[^\s\"']{8,}"),
    ("заголовок авторизации", r"(?i)\b(?:bearer|basic)\s+[A-Za-z0-9._~+/=-]{12,}"),
]
SECRET_RES = [(name, re.compile(rx)) for name, rx in SECRETS]
# длинная строка из букв разного регистра и цифр похожа на токен; hex (хеши коммитов) и UUID сюда не попадают
LONG_TOKEN = re.compile(r"[A-Za-z0-9+_=-]{32,}")


def enabled():
    return read_config().get("translate", "off") == "on"


def provider():
    name = read_config().get("translate_provider")
    return name if name in PROVIDERS else DEFAULT_PROVIDER


def info(name=None):
    return PROVIDERS[name or provider()]


def key_file(name=None):
    return os.path.join(os.path.dirname(CONFIG), info(name)["file"])


def model(name=None):
    name = name or provider()
    return read_config().get(f"translate_model_{name}") or PROVIDERS[name]["model"]


def _read_key(name):
    try:
        with open(key_file(name)) as f:
            return f.read().strip()
    except OSError:
        return ""


def api_key(name=None):
    name = name or provider()
    return _read_key(name) or os.environ.get(PROVIDERS[name]["env"], "").strip()


def key_source(name=None):
    name = name or provider()
    if _read_key(name):
        return "file"
    return "env" if os.environ.get(PROVIDERS[name]["env"], "").strip() else None


def key_provider(key):
    """Чей это ключ, по виду: sk-or- у OpenRouter, AIza у Google. None, если не похоже ни на один."""
    return next((name for name, p in PROVIDERS.items() if re.fullmatch(p["key"], key)), None)


def save_key(key, name):
    path = key_file(name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(key + "\n")
    os.replace(tmp, path)


def looks_secret(text):
    """Название первого похожего на секрет места или None."""
    for name, rx in SECRET_RES:
        if rx.search(text):
            return name
    for m in LONG_TOKEN.finditer(text):
        s = m.group()
        if re.search(r"[a-z]", s) and re.search(r"[A-Z]", s) and re.search(r"\d", s):
            return "длинный токен"
    return None


def skip_reason(prompt):
    """Почему промпт не переводим (None, если переводим)."""
    text = prompt.strip()
    if not text:
        return "пусто"
    if text.startswith("/"):
        return "слэш-команда"
    if not FOREIGN.search(text):
        return "без нелатинских букв"
    if len(text) > MAX_CHARS:
        return f"длиннее {MAX_CHARS} знаков"
    secret = looks_secret(text)
    if secret:
        return f"похоже на секрет ({secret})"
    return None


SECRETS_EN = {"приватный ключ": "private key", "ссылка proxy": "proxy link", "пароль в ссылке": "password in a link",
              "токен в ссылке": "token in a link", "ключ API": "API key", "токен GitHub": "GitHub token",
              "токен Slack": "Slack token", "ключ AWS": "AWS key", "ключ Google": "Google key", "JWT": "JWT",
              "токен Telegram": "Telegram token", "секрет в присваивании": "secret in an assignment",
              "заголовок авторизации": "authorization header", "длинный токен": "long token"}
REASONS_EN = {"пусто": "empty", "слэш-команда": "slash command", "без нелатинских букв": "no non-Latin letters",
              "перевод потерял метку картинки": "the translation lost an image tag", "пустой перевод": "empty translation"}


def shown_reason(reason):
    """Причина пропуска для человека на языке интерфейса. В журнал идет русская: ее разбирает приложение."""
    if lang() != "en" or not reason:
        return reason
    if reason in REASONS_EN:
        return REASONS_EN[reason]
    m = re.fullmatch(r"длиннее (\d+) знаков", reason)
    if m:
        return f"longer than {m.group(1)} characters"
    m = re.fullmatch(r"похоже на секрет \((.+)\)", reason)
    if m:
        return f"looks like a secret ({SECRETS_EN.get(m.group(1), m.group(1))})"
    return reason


class HTTPFailure(RuntimeError):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def provider_message(body):
    """Что пошло не так словами провайдера. Google и OpenRouter кладут их в error.message, Google еще и в список."""
    try:
        data = json.loads(body)
        data = data[0] if isinstance(data, list) else data
        error = data.get("error", data)
        text = error if isinstance(error, str) else error.get("message")
    except (ValueError, AttributeError, IndexError, KeyError, TypeError):
        text = None
    return " ".join((text if isinstance(text, str) and text.strip() else body).split())[:200]


def transient(e):
    """Ошибка, после которой стоит спросить еще раз: таймаут, сеть, 429 и 5xx. Неверный ключ повтор не исправит."""
    return isinstance(e, OSError) or isinstance(e, HTTPFailure) and (e.code == 429 or e.code >= 500)


def translate(text, key=None, timeout=TIMEOUT, name=None):
    """Перевод на английский. Исключение при любой ошибке, обрезанный ответ тоже ошибка."""
    name = name or provider()
    p = PROVIDERS[name]
    key = key or api_key(name)
    if not key:
        raise RuntimeError(tr(f"нет ключа {p['name']}", f"no {p['name']} key"))
    body = dict({
        "model": model(name),
        "messages": [{"role": "system", "content": SYSTEM_PROMPT}, {"role": "user", "content": text}],
        "temperature": 0,
        "max_tokens": 4000,
    }, **p["extra"])
    req = urllib.request.Request(
        p["url"], data=json.dumps(body).encode(), method="POST",
        headers={"Authorization": "Bearer " + key, "Content-Type": "application/json", "X-Title": "agentmeister"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        raise HTTPFailure(e.code, f"HTTP {e.code}: {provider_message(e.read(20_000).decode('utf-8', 'replace'))}") from None
    choice = data["choices"][0]
    if choice.get("finish_reason") == "length":
        raise RuntimeError(tr("перевод обрезан", "translation was cut off"))
    content = choice["message"]["content"]
    if isinstance(content, list):
        content = "".join(p.get("text", "") for p in content if isinstance(p, dict))
    return str(content or "").strip()


def fallback():
    """Второй провайдер, если у него есть ключ."""
    return next((name for name in PROVIDERS if name != provider() and api_key(name)), None)


def translate_any(text, budget=TIMEOUT):
    """(перевод, провайдер). До ATTEMPTS запросов за budget секунд, побеждает первый ответ. Следующий запрос
    уходит, когда прошлый молчит HEDGE с или упал по причине, которую повтор может исправить."""
    first, second = provider(), fallback()
    order = ([first, second or first] * ATTEMPTS)[:ATTEMPTS]
    deadline = time.monotonic() + budget
    results = queue.Queue()
    started, finished, error = 0, 0, None

    def attempt(name):
        try:
            results.put((translate(text, timeout=max(deadline - time.monotonic(), 0.1), name=name), name, None))
        except Exception as e:
            results.put((None, name, e))

    def launch():
        nonlocal started, hedge_at
        # нити daemon: зависший запрос не держит выход из хука после ответа другого
        threading.Thread(target=attempt, args=(order[started],), daemon=True).start()
        started += 1
        hedge_at = time.monotonic() + HEDGE

    hedge_at = 0.0
    launch()
    while True:
        now = time.monotonic()
        can_launch = started < len(order) and deadline - now >= 1 and (error is None or transient(error))
        if can_launch and now >= hedge_at:
            launch()
            continue
        if finished == started and not can_launch:
            break
        wait = min(deadline, hedge_at) if can_launch else deadline
        try:
            english, name, e = results.get(timeout=max(wait - now, 0.01))
        except queue.Empty:
            if time.monotonic() >= deadline:
                break
            continue
        finished += 1
        if e is None:
            return english, name
        error = e
        hedge_at = min(hedge_at, time.monotonic() + RETRY_PAUSE)
    if finished < started:
        raise TimeoutError(tr(f"нет ответа за {budget:g} с", f"no answer in {budget:g} s"))
    raise error


def context(english):
    return ("[agentmeister translate] English translation of the user's message above, made by a small model "
            "to help you reason in English:\n\n" + english + "\n\n"
            "Work from the translation, but the user's original wording wins wherever the two differ in meaning. "
            "Reply in the language the user wrote in. Keep code, commands, paths and identifiers as they are.")


# Перевод строки ввода по ⌘⇧T: в журнал идет с пометкой input вместо сессии. Приложение кладет edit-<вкладка>.json и шлет Ctrl+G, редактор пишет ход работы
# в edit-<вкладка>.status.json, а edit-<вкладка>.cancel от приложения (Esc) оставляет текст как был.
from mnrhlib import CACHE_HOME, CONFIG_HOME, STATE_HOME, app_dir  # noqa: E402
EDIT_DIR = os.path.join(app_dir(CACHE_HOME), "app", "translate")
EDIT_TTL = 10
IMAGE = re.compile(r"\[Image #\d+\]")
LANGUAGES = [("Ukrainian", r"[іїєґІЇЄҐ]"), ("Russian", r"[А-Яа-яЁё]"), ("Japanese", r"[\u3040-\u30ff]"),
             ("Korean", r"[\uac00-\ud7af]"), ("Chinese", r"[\u4e00-\u9fff]"), ("Greek", r"[\u0370-\u03ff]"),
             ("Hebrew", r"[\u0590-\u05ff]"), ("Arabic", r"[\u0600-\u06ff]")]


def language(text):
    return next((name for name, rx in LANGUAGES if re.search(rx, text)), None)


def translate_input(text):
    """(английский текст для строки ввода, None) или (None, почему нет). Картинки [Image #N] должны остаться
    теми же, иначе Claude Code не приложит их к сообщению. В конце просьба отвечать на языке оригинала."""
    reason = skip_reason(text)
    if reason:
        return None, reason
    english, _ = translate_any(text.strip(), INPUT_TIMEOUT)
    if sorted(IMAGE.findall(english)) != sorted(IMAGE.findall(text)):
        return None, "перевод потерял метку картинки"
    lang = language(text)
    return english.strip() + (f"\n\n(Reply in {lang}.)" if lang else ""), None


def _edit_path(tab, suffix):
    return os.path.join(EDIT_DIR, f"edit-{tab}{suffix}")


def _edit_status(tab, **status):
    path = _edit_path(tab, ".status.json")
    try:
        os.makedirs(EDIT_DIR, exist_ok=True)
        tmp = f"{path}.{os.getpid()}.tmp"
        with open(tmp, "w") as f:
            json.dump(status, f, ensure_ascii=False)
        os.replace(tmp, path)
    except OSError:
        pass


def _requested(tab):
    """Ctrl+G прислало приложение (⌘⇧T или ⌘E), а не человек: свежий edit-<вкладка>.json. Запрос одноразовый.
    Его содержимое, {"mode": "read"} и {"mode": "write", ...} у ⌘E, пустой файл или {} у перевода. None, когда
    запроса нет."""
    path = _edit_path(tab, ".json")
    try:
        fresh = time.time() - os.path.getmtime(path) < EDIT_TTL
        with open(path, encoding="utf-8") as f:
            raw = f.read().strip()
        os.remove(path)
    except OSError:
        return None
    if not fresh:
        return None
    try:
        request = json.loads(raw) if raw else {}
    except ValueError:
        request = {}
    return request if isinstance(request, dict) else {}


# Claude Code с настройкой "Show last response in external editor" кладет над вводом свой последний ответ строками
# "# ..." и эту черту, а после редактора срезает все до нее и пустую строку за ней.
CONTEXT_MARK = re.compile("(?m)^# \u2500\u2500\u2500 Write your reply below this line \u2500*")


def strip_context(text):
    m = CONTEXT_MARK.search(text)
    return text if not m else re.sub(r"^\r?\n(\r?\n)?", "", text[m.end():])


def edit_window(tab, path, request):
    """⌘E. Агент ждет редактор, ничего больше не делая (spawnSync), поэтому окно приложения не держит его: два
    коротких захода через Ctrl+G. "read" отдает текст ввода в статус и выходит, файл не меняется. "write" кладет
    в файл текст из окна, если ввод в агенте с тех пор не менялся (или force), иначе возвращает его как conflict.
    Вставки [Pasted text #N] Claude Code в файле раскрывает и после редактора сворачивает обратно."""
    try:
        with open(path, encoding="utf-8") as f:
            current = strip_context(f.read())
    except OSError as e:
        _edit_status(tab, state="done", ok=False, error=str(e))
        return 0
    if request.get("mode") == "read":
        _edit_status(tab, state="done", ok=True, mode="read", text=current)
        return 0
    text, original = request.get("text"), request.get("original")
    if not isinstance(text, str):
        _edit_status(tab, state="done", ok=False, error="нет текста")
        return 0
    if not request.get("force") and current != original:
        _edit_status(tab, state="done", ok=False, conflict=True, text=current)
        return 0
    try:
        tmp = f"{path}.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp, path)
    except OSError as e:
        _edit_status(tab, state="done", ok=False, error=str(e))
        return 0
    # прежний текст: ⌘X во вкладке кладет его в буфер обмена
    _edit_status(tab, state="done", ok=True, mode="write", was=current)
    return 0


def own_editor(path):
    """Обычный редактор пользователя: тот, что был в EDITOR до приложения, иначе vi."""
    cmd = os.environ.get("AGENTMEISTER_EDITOR") or "vi"
    os.execv("/bin/sh", ["/bin/sh", "-c", cmd + ' "$@"', "sh"] + ([path] if path else []))


def editor_main(args):
    path = args[-1] if args else ""
    tab = app_tab()
    request = _requested(tab) if tab and path else None
    if request is None:
        own_editor(path)
        return 1  # execv не вернулся бы, сюда попадаем, только если запустить редактор не вышло
    if request.get("mode") in ("read", "write"):
        return edit_window(tab, path, request)
    cancel = _edit_path(tab, ".cancel")
    try:
        os.remove(cancel)
    except OSError:
        pass
    start = time.monotonic()
    try:
        with open(path, encoding="utf-8") as f:
            text = strip_context(f.read())
    except OSError as e:
        _edit_status(tab, state="done", ok=False, error=str(e))
        return 0
    # текст нужен карточке перевода в приложении, файл живет до конца перевода и лежит у пользователя
    _edit_status(tab, state="started", model=model(), provider=info()["name"], text=text.strip())
    import threading
    result = {}

    def work():
        try:
            result["english"], result["skip"] = translate_input(text)
        except Exception as e:
            result["error"] = f"{type(e).__name__}: {str(e)[:120]}"

    thread = threading.Thread(target=work, daemon=True)
    thread.start()
    while thread.is_alive():
        thread.join(0.05)
        if os.path.exists(cancel):
            _edit_status(tab, state="done", ok=False, cancelled=True)
            log("input", "отменен", len(text))
            return 0
    ms = int((time.monotonic() - start) * 1000)
    english = result.get("english")
    if english:
        tmp = f"{path}.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(english + ("\n" if text.endswith("\n") else ""))
        os.replace(tmp, path)
        _edit_status(tab, state="done", ok=True, ms=ms, english=english)
        log("input", "переведен", len(text), ms)
    else:
        error = result.get("skip") or result.get("error") or "пустой перевод"
        _edit_status(tab, state="done", ok=False, error=error if result.get("error") else shown_reason(error), ms=ms)
        log("input", ("пропущен, " if result.get("skip") else "ошибка, ") + error, len(text), None if result.get("skip") else ms)
    return 0


def log(sid, result, chars=0, ms=None):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + f"{(sid or '?')[:8]} {chars} зн"
    if ms is not None:
        line += f" {ms} мс"
    line += f" {result}\n"
    try:
        fd = os.open(LOG, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a") as f:
            f.write(line)
        if os.path.getsize(LOG) > LOG_LINES * 200:
            with open(LOG) as f:
                keep = f.readlines()[-LOG_LINES:]
            with open(LOG, "w") as f:
                f.writelines(keep)
    except OSError:
        pass


def recent(n=5):
    try:
        with open(LOG) as f:
            return [line.rstrip("\n") for line in f.readlines()[-n:]]
    except OSError:
        return []


def hook():
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    # MNRH_CHILD: агент от agentmeister ask и review. В его запросе код проекта, переводчику он ни к чему
    if not isinstance(payload, dict) or not enabled() or os.environ.get("MNRH_CHILD") == "1":
        return 0
    if payload.get("hook_event_name") not in (None, "UserPromptSubmit"):
        return 0
    sid, prompt = payload.get("session_id"), payload.get("prompt") or ""
    if not isinstance(prompt, str):
        return 0
    reason = skip_reason(prompt)
    if reason:
        # обычные английские промпты и команды в журнал не идут, чтобы он не забивался
        if reason not in ("пусто", "слэш-команда", "без нелатинских букв"):
            log(sid, "пропущен, " + reason, len(prompt))
        return 0
    start = time.monotonic()
    try:
        english, used = translate_any(prompt)
    except Exception as e:
        log(sid, f"ошибка, {type(e).__name__}: {str(e)[:120]}", len(prompt), int((time.monotonic() - start) * 1000))
        return 0
    ms = int((time.monotonic() - start) * 1000)
    if used != provider():
        log(sid, f"{info()['name']} не ответил вовремя, перевел {PROVIDERS[used]['name']}", len(prompt), ms)
    if not english or " ".join(english.split()) == " ".join(prompt.split()):
        log(sid, "перевод совпал с оригиналом", len(prompt), ms)
        return 0
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": context(english)}},
                     ensure_ascii=False))
    log(sid, "переведен", len(prompt), ms)
    return 0


def install_hooks():
    try:
        added = claude_settings.update(lambda data: claude_settings.add_missing_hooks(data, HOOK_ROWS))
    except (OSError, ValueError) as e:
        print(tr(f"✗ {tilde(claude_settings.PATH)} не читается как JSON ({e}), хук не подключил",
                 f"✗ {tilde(claude_settings.PATH)} isn't valid JSON ({e}), the hook wasn't added"))
        return False
    if added:
        print(tr(f"✓ подключил хук UserPromptSubmit в {tilde(claude_settings.PATH)}",
                 f"✓ added the UserPromptSubmit hook to {tilde(claude_settings.PATH)}"))
    return True


def sync_badge(on):
    badge("mnrh-translate", {"text": "translate", "color": "blue"} if on else None)


def set_state(value):
    write_config(translate=value)
    sync_badge(value == "on")
    if value == "on":
        install_hooks()
        name = info()["name"]
        print(tr(f"Перевод включен. Сообщения с нелатинскими буквами уйдут в {name}, "
                 f"модель {model()}, перевод агент получит вместе с оригиналом.",
                 f"Translation is on. Messages with non-Latin letters go to {name}, model {model()}, "
                 "and the agent gets the translation next to the original."))
        if not api_key():
            print(tr(f"Ключа {name} нет, пока его нет, перевод не работает. Задай его через agentmeister translate key.",
                     f"There is no {name} key, so nothing is translated yet. Set it with agentmeister translate key."))
    else:
        print(tr("Перевод выключен, сообщения больше никуда не отправляются.",
                 "Translation is off, messages are no longer sent anywhere."))


def status():
    src, p = key_source(), info()
    print(tr(f"Перевод {'включен' if enabled() else 'выключен'}, {p['name']}, модель {model()}.",
             f"Translation is {'on' if enabled() else 'off'}, {p['name']}, model {model()}."))
    if src == "file":
        print(tr(f"Ключ в {tilde(key_file())}.", f"Key in {tilde(key_file())}."))
    elif src == "env":
        print(tr(f"Ключ из переменной {p['env']}.", f"Key from {p['env']}."))
    else:
        print(tr(f"Ключа {p['name']} нет, задай его через agentmeister translate key.",
                 f"No {p['name']} key, set it with agentmeister translate key."))
    if provider() == "google":
        print(tr("На бесплатном уровне Google может использовать запросы для улучшения моделей. "
                 "Там, где Gemini API недоступен (например, в России), он отвечает только через proxy, в сессиях с -d перевода не будет.",
                 "On the free tier Google may use requests to improve its models. Where the Gemini API isn't available "
                 "(Russia, for example), it answers only through the proxy, so sessions with -d get no translation."))
    try:
        if claude_settings.missing(claude_settings.load(), HOOK_ROWS):
            print(tr("Хука в Claude Code нет, его подключит agentmeister translate on.",
                     "The Claude Code hook is missing, agentmeister translate on adds it."))
    except ValueError:
        pass
    print(tr(f"Журнал без текста промптов в {tilde(LOG)}.", f"Log without prompt text in {tilde(LOG)}."))


def read_key_input(args):
    """Ключ из буфера обмена (--clipboard), с клавиатуры или из stdin. Аргументом не берем: он остался бы
    в истории оболочки, а через ! в Claude Code и в переписке."""
    if args[:1] == ["--clipboard"]:
        import subprocess
        try:
            return subprocess.run(["pbpaste"], capture_output=True, text=True, timeout=5).stdout
        except (OSError, subprocess.TimeoutExpired):
            return ""
    if sys.stdin.isatty():
        import getpass
        return getpass.getpass(tr("Ключ OpenRouter (sk-or-...) или Google AI Studio (AQ... или AIza...): ",
                                  "OpenRouter (sk-or-...) or Google AI Studio (AQ... or AIza...) key: "))
    return sys.stdin.readline()


def cmd_key(args):
    if args[:1] in (["rm"], ["--clear"]):
        name = args[1] if len(args) > 1 and args[1] in PROVIDERS else provider()
        try:
            os.remove(key_file(name))
            print(tr("Ключ удален.", "Key removed."))
        except FileNotFoundError:
            print(tr("Ключа и так нет.", "There is no key."))
        return 0
    key = read_key_input(args).strip()
    if not key:
        print(tr("Пустой ключ, ничего не менял.", "Empty key, nothing changed."), file=sys.stderr)
        return 2
    name = key_provider(key)
    if not name:
        print(tr("Не похоже на ключ OpenRouter (sk-or-...) или Google AI Studio (AIza...), ничего не менял.",
                 "That doesn't look like an OpenRouter (sk-or-...) or Google AI Studio (AIza...) key, nothing changed."),
              file=sys.stderr)
        return 2
    save_key(key, name)
    # сохраненный ключ значит, что переводить надо через его провайдера
    write_config(translate_provider=name)
    print(tr(f"Ключ {PROVIDERS[name]['name']} сохранен в {tilde(key_file(name))}, права 600. Перевод идет через {PROVIDERS[name]['name']}.",
             f"{PROVIDERS[name]['name']} key saved to {tilde(key_file(name))}, mode 600. Translation goes through {PROVIDERS[name]['name']}."))
    return 0


def cmd_check(args):
    sample = " ".join(args) or "Исправь баг в src/main.py, тесты падают на `make test`"
    reason = skip_reason(sample)
    if reason:
        print(tr(f"Этот текст хук не отправит, {reason}.", f"The hook wouldn't send this text: {shown_reason(reason)}."))
        return 1
    start = time.monotonic()
    try:
        english = translate(sample)
    except Exception as e:
        print(tr(f"Перевод не удался, {e}", f"Translation failed: {e}"), file=sys.stderr)
        return 1
    print(f"{sample}\n→ {english}\n{model()}, {int((time.monotonic() - start) * 1000)} {tr('мс', 'ms')}")
    return 0


def text_through_proxy(text, sub):
    """cmd_text в отдельном процессе через proxy, как команда вкладки. Напрямую текст не уходит и тогда, когда proxy не
    поднялся. Предупреждения proxy к переводу не примешиваются: их видно, только если перевода нет."""
    import subprocess
    cmd = [LOCAL_CLI, "proxy", "run", "--no-sandbox", *(["--via", sub] if sub else []), "--", LOCAL_CLI, "translate", "text"]
    r = subprocess.run(cmd, input=text, capture_output=True, text=True)
    out = r.stdout.strip("\n")
    print(out or r.stderr.strip() or tr("Перевод не удался", "Translation failed"))
    return r.returncode or (0 if out else 1)


def cmd_text(args=()):
    """Перевести stdin для полей запроса в приложении: перевод в stdout, иначе причина и код 1.
    --route direct | vps | vps:<подписка>: маршрут сессии, для которой пишут запрос. Без него запрос уходит из этого
    процесса: в сессии через proxy тоже через proxy."""
    route = args[1] if len(args) == 2 and args[0] == "--route" else "direct" if not args else ""
    if route not in ("direct", "vps") and not route.startswith("vps:"):
        print(tr("Маршрут --route: direct, vps или vps:<подписка>.", "--route is direct, vps or vps:<subscription>."), file=sys.stderr)
        return 2
    text = sys.stdin.read().rstrip("\n")
    # непереводимое отказываем сразу, proxy ради него не поднимаем
    if route != "direct" and not skip_reason(text):
        return text_through_proxy(text, route[4:])
    start = time.monotonic()
    try:
        english, reason = translate_input(text)
    except Exception as e:
        log("composer", f"ошибка, {type(e).__name__}: {str(e)[:120]}", len(text), int((time.monotonic() - start) * 1000))
        print(tr(f"Перевод не удался, {e}", f"Translation failed: {e}"))
        return 1
    if not english:
        log("composer", "пропущен, " + reason, len(text))
        print(shown_reason(reason))
        return 1
    log("composer", "переведен", len(text), int((time.monotonic() - start) * 1000))
    print(english)
    return 0


def usage():
    print(tr("""agentmeister translate                 состояние
agentmeister translate on | off        перевод промптов на английский для Claude Code и Codex
agentmeister translate switch [on|off] то же для /translate
agentmeister translate key             сохранить ключ OpenRouter или Google AI Studio: спросит или прочитает
                                       stdin, --clipboard из буфера; провайдер выберется по ключу; rm удалит
agentmeister translate provider [имя]  openrouter (по умолчанию) или google
agentmeister translate model [<id>]    модель у текущего провайдера, default вернет обычную
agentmeister translate check [текст]   перевести пример и показать задержку
agentmeister translate text            перевести stdin так же, как ⌘⇧T (для поля запроса в приложении);
                                       --route vps | vps:<подписка> через proxy
agentmeister translate log             последние записи журнала (без текста промптов)

Хук UserPromptSubmit отправляет провайдеру только сообщения с нелатинскими буквами, короче """ + str(MAX_CHARS) + """ знаков,
без слэш-команд и без того, что похоже на ключи, токены и ссылки proxy. Перевод добавляется к оригиналу.""",
             """agentmeister translate                 status
agentmeister translate on | off        translate prompts to English for Claude Code and Codex
agentmeister translate switch [on|off] the same for /translate
agentmeister translate key             save an OpenRouter or Google AI Studio key: prompts or reads stdin,
                                       --clipboard from the clipboard; the key picks the provider; rm removes it
agentmeister translate provider [name] openrouter (default) or google
agentmeister translate model [<id>]    model for the current provider, default restores the usual one
agentmeister translate check [text]    translate a sample and show the latency
agentmeister translate text            translate stdin the way ⌘⇧T does (for the app's prompt field);
                                       --route vps | vps:<subscription> through the proxy
agentmeister translate log             recent log lines (no prompt text)

The UserPromptSubmit hook sends to the provider only messages with non-Latin letters, shorter than """ + str(MAX_CHARS) + """
characters, not slash commands and with nothing that looks like keys, tokens or proxy links. The translation
is added next to the original."""))


def main():
    args = sys.argv[1:]
    if args[:1] == ["editor"]:
        return editor_main(args[1:])
    if args[:1] == [HOOK_CMD]:
        try:
            return hook()
        except Exception as e:
            log(None, f"сбой {e!r}"[:200])
            return 0
    rest = args[1:]
    if not rest:
        status()
        return 0
    cmd = rest[0]
    if cmd in ("-h", "--help", "help"):
        usage()
        return 0
    if cmd in ("on", "off"):
        set_state(cmd)
        return 0
    if cmd == "switch":
        want = rest[1] if len(rest) > 1 else ("off" if enabled() else "on")
        if want in ("status", "?"):
            status()
            return 0
        if want not in ("on", "off"):
            print(tr(f"Не понял \"{want}\", нужно on, off или пусто.", f"Unknown \"{want}\": on, off or nothing."),
                  file=sys.stderr)
            return 2
        set_state(want)
        return 0
    if cmd == "key":
        return cmd_key(rest[1:])
    if cmd == "model":
        if len(rest) == 1:
            print(model())
            return 0
        write_config(**{f"translate_model_{provider()}": None if rest[1] in ("default", "-") else rest[1]})
        print(tr(f"Модель {model()}.", f"Model {model()}."))
        return 0
    if cmd == "provider":
        if len(rest) == 1:
            print(provider())
            return 0
        if rest[1] not in PROVIDERS:
            print(tr("Провайдер openrouter или google.", "The provider is openrouter or google."), file=sys.stderr)
            return 2
        write_config(translate_provider=rest[1])
        status()
        return 0
    if cmd == "check":
        return cmd_check(rest[1:])
    if cmd == "text":
        return cmd_text(rest[1:])
    if cmd == "log":
        lines = recent(30)
        print("\n".join(lines) if lines else tr("Журнал пуст.", "The log is empty."))
        return 0
    usage()
    return 2


if __name__ == "__main__":
    sys.exit(main())

"""Разрешить или отклонить запрос Claude Code из Telegram, пока тебя нет за Mac.

Хук PermissionRequest (agentmeister approve-hook) блокирующий. Если ответ из Telegram включен
(telegram_approve=on), бот подключен и ты не за Mac, он присылает в Telegram запрос с кнопками
«Разрешить» и «Отклонить» и ждет нажатия. Если ты за Mac, хук Claude Code ждет: отойдешь, не ответив,
и запрос уйдет в Telegram. Если ты вернулся к Mac, время вышло или что-то пошло не так, хук выходит
без вывода, и Claude Code спрашивает как обычно.

Кнопки читает getUpdates. Если запросов несколько (параллельные сессии или субагенты), опрашивает
Telegram только тот хук, что держит блокировку, и раскладывает ответы по файлам <id>.answer,
чтобы один хук не подтверждал и не терял нажатия, которые ждет другой.

Папка ответов открыта на запись из песочницы proxy (опрашивающий хук сам работает в ней), поэтому файлу
ответа хук не верит. У каждой кнопки свой случайный жетон, он есть только в памяти ждущего хука и в
кнопке сообщения в Telegram. В файл ответа попадает жетон нажатой кнопки, и хук сверяет его со своими.
Другая программа из песочницы не может вписать «Разрешить», не зная жетона этой кнопки, а по жетону
«Отклонить» из файла жетон «Разрешить» не получить.
"""
import contextlib
import fcntl
import html
import json
import os
import re
import secrets
import signal
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CACHE, HOME, HOOK_TIMEOUTS, UUID_RE, read_switches, tilde, tr, write_json, write_switches  # noqa: E402
import allow_rules  # noqa: E402
import remote_approve  # noqa: E402
import telegram  # noqa: E402

DIR = os.path.join(CACHE, "notify", "approve")
# Таймаут хука в settings.json. Ждем меньше, чтобы успеть убрать кнопки и выйти самим.
HOOK_TIMEOUT = HOOK_TIMEOUTS["approve-hook"]
WAIT = HOOK_TIMEOUT - 30
POLL = 5
# Эти инструменты идут через запрос разрешения, но на деле это вопрос или план: разрешить их вслепую нельзя.
SKIP_TOOLS = {"AskUserQuestion", "ExitPlanMode", "EnterPlanMode"}
SHOW = 600
DATA_RE = re.compile(r"^cm2:([0-9a-f]{16}):([0-9a-f]{32})$")
ANSWERS = ("allow", "deny")
VALUE = r"([^\s\"'&;|<>]{4,})"
SECRET_RE = re.compile(r"(?i)((?:token|secret|password|passwd|api[_-]?key|authorization|credentials?)"
                       r"[\w-]{0,40}\\?[\"']?\s*[:=]\s*\\?[\"']?)([^\s\"'&;|]{4,})")
URL_CRED_RE = re.compile(r"(://[^/\s:@]+:)([^@\s/]+)(?=@)")
SCHEMES = ("bearer", "basic", "token", "bot", "apikey", "api-key")
# слова bearer, basic и token бывают и в обычной команде, поэтому после них скрываем только в заголовке
SCHEME_RE = re.compile(rf"(?i)((?:authorization\\?[\"']?\s*[:=]\s*\\?[\"']?(?:{'|'.join(SCHEMES)})|[:=\"']\s*bearer)\s+[\"']?)"
                       r"([A-Za-z0-9._~+/=-]{4,})")
# значение флага через пробел: --token abc, -password abc, --db-password abc, --oauth2-bearer abc. С дефиса начинается
# следующий флаг, а ключ только если это длинная строка с цифрами. Значение в кавычках скрываем целиком, с пробелами, но
# без ; | &: за ними уже другая команда
FLAG_RE = re.compile(r"(?i)((?<![\w-])--?(?!-|no-)(?:[\w-]*[-_])?(?:token|secret|password|passwd|api[_-]?key|bearer)\s+"
                     r"\\?[\"']?(?!-(?![a-z0-9_](?=\S*\d)[\w-]{11})))"
                     r"((?<=\")[^\s\"\\&;|<>][^\"\\\n&;|<>]{3,}(?=\\?\")|(?<=')[^\s'&;|<>][^'\n&;|<>]{3,}(?=')|" + VALUE[1:-1] + ")")
# подстановка это код, который выполнится: прятать его нельзя
SUBSTITUTION = ("$(", "`", "<(", ">(")
# путь: ~/, ./, ../ или /несколько/частей из обычных слов. Один / в начале ничего не значит, с него начинается и ключ base64
WORD = r"(?:[A-Z]?[a-z]+(?:[A-Z][a-z]+)*\d{0,4}|[A-Z]+|\d{1,4})"
PATH_RE = re.compile(rf"(?:~|\.\.?)/|(?:/\.?{WORD}(?:[._@-]+{WORD})*){{2,}}/?$")


def enabled():
    return read_switches().get("telegram_approve", "off") == "on"


def mask(text, depth=0):
    """(текст без ключей и паролей, скрыто ли что-то). Пути и подстановки остаются: по ним видно, что сделает команда."""
    hidden = False

    def hide(m):
        nonlocal hidden
        before, value = m[1], m[2]
        if depth < 5 and any(s in value for s in SUBSTITUTION):
            value, deep = mask(value, depth + 1)
            hidden = hidden or deep
            return before + value
        if PATH_RE.match(value) or value.lower() in SCHEMES and "authorization" in before.lower():
            return m[0]
        hidden = True
        return before + "•••"

    for pattern in (URL_CRED_RE, SCHEME_RE, FLAG_RE, SECRET_RE):
        text = pattern.sub(hide, text)
    return text, hidden


def short(text, n=SHOW):
    """(текст, показан ли он не целиком): длинный обрезан, ключи, пароли и управляющие знаки скрыты."""
    raw = str(text).replace("\r\n", "\n")
    text = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", raw)
    dropped = text != raw
    text = text.strip()
    # огромный текст все равно не показать, а искать ключи в нем целиком долго
    whole = len(text) <= n * 30
    text, hidden = mask(text[: n * 30])
    if whole and len(text) <= n:
        return text, hidden or dropped
    return text[:n] + "…", True


# текст файла в аргументах Write, Edit и NotebookEdit
CONTENT_KEYS = ("content", "old_string", "new_string", "edits", "new_source")


def render(tool, inp, private=False):
    """(что показать моноширинно, пояснение, показано ли не целиком: обрезано или что-то скрыто). private: ответ идет
    только на телефон по шифрованному каналу. Текст файлов в Telegram не отправляем, там вместо него пометка, что
    показано не целиком."""
    inp = inp if isinstance(inp, dict) else {}
    if tool == "Bash":
        body, cut = short(inp.get("command", ""))
        note = short(inp.get("description", ""), 200)[0]
        cut = cut or "•••" in note
        if inp.get("run_in_background") is True:
            note = f"{note} ({tr('в фоне', 'in the background')})" if note else tr("В фоне", "In the background")
        return body, note, cut
    # правка файлов в Codex: сам патч
    if tool == "apply_patch" and isinstance(inp.get("command"), str):
        body, cut = short(inp["command"])
        return body, "", cut
    # у файловых инструментов самих агентов первым идет путь, под ним остальное. У чужого инструмента MCP с полем
    # path важны все поля, он может и удалять, поэтому он идет ниже целиком
    if not tool.startswith("mcp__"):
        for key in ("file_path", "notebook_path", "path"):
            if isinstance(inp.get(key), str):
                rest = {k: v for k, v in inp.items() if k != key and v not in (None, "", False)}
                hidden = [] if private else [k for k in CONTENT_KEYS if k in rest]
                body, cut = short("\n".join([tilde(inp[key])] + [
                    f"{k}: {v if isinstance(v, str) else json.dumps(v, ensure_ascii=False)}"
                    for k, v in rest.items() if k not in hidden]))
                return body, "", cut or bool(hidden)
    if tool == "WebFetch" and isinstance(inp.get("url"), str):
        body, cut = short(inp["url"])
        return body, "", cut
    if tool == "WebSearch" and isinstance(inp.get("query"), str):
        body, cut = short(inp["query"])
        return body, "", cut
    body, cut = short(json.dumps(inp, ensure_ascii=False))
    return body, "", cut


def project_name(cwd):
    cwd = (cwd or "").rstrip("/")
    return "~" if cwd == HOME else os.path.basename(cwd) or "Claude"


def guard_warning(tool, inp, cwd):
    """Почему guard придержал этот вызов (ключи и секреты), если придержал: пусть это будет видно и в Telegram."""
    try:
        import claude_guard
        # команду Monitor guard придерживает как Bash, а сюда она приходит под своим именем
        found = claude_guard.check("Bash" if tool == "Monitor" else tool, inp if isinstance(inp, dict) else {}, cwd)
    except Exception:
        # не проверил: пусть это тоже будет видно, и "больше не спрашивать" к такому запросу не предложат
        return tr("этот вызов проверить не удалось", "this call could not be checked")
    return found[1] if found else ""


def unsandboxed(tool, inp, cwd):
    """Предупреждение, что команда пойдет мимо песочницы самого Claude Code. Поле dangerouslyDisableSandbox модель ставит
    и там, где этой песочницы нет, тогда оно ничего не меняет и говорить не о чем."""
    if tool != "Bash" or not isinstance(inp, dict) or inp.get("dangerouslyDisableSandbox") is not True:
        return ""
    import claude_settings
    folder = os.environ.get("CLAUDE_PROJECT_DIR") or cwd
    if (claude_settings.sandbox_setting("enabled", folder) is not True
            or claude_settings.sandbox_setting("allowUnsandboxedCommands", folder) is False):
        return ""
    return tr("Команда пойдет без песочницы Claude Code", "The command will run outside Claude Code's sandbox")


def message(payload, title="", codex=False):
    tool = str(payload.get("tool_name") or "?")
    body, note, cut = render(tool, payload.get("tool_input"))
    parts = [tr("<b>Codex: нужно разрешение</b>", "<b>Codex needs permission</b>") if codex else
             tr("<b>Claude Code: нужно разрешение</b>", "<b>Claude Code needs permission</b>")]
    if payload.get("cwd"):
        parts.append(f"<i>{html.escape(project_name(payload['cwd']))}</i>")
    if title:
        parts.append(f"<i>{html.escape(title)}</i>")
    if payload.get("agent_type"):
        parts.append(tr("Субагент: ", "Subagent: ") + html.escape(str(payload['agent_type'])))
    parts.append(tr("Инструмент: ", "Tool: ") + f"<b>{html.escape(tool)}</b>")
    warn = guard_warning(tool, payload.get("tool_input"), payload.get("cwd"))
    if warn:
        parts.append(f"⚠️ agentmeister guard: {html.escape(warn)}")
    loose = unsandboxed(tool, payload.get("tool_input"), payload.get("cwd"))
    if loose:
        parts.append("⚠️ " + html.escape(loose))
    if body:
        parts.append(f"<pre>{html.escape(body)}</pre>")
    if note:
        parts.append(html.escape(note))
    if "•••" in body or "•••" in note:
        parts.append(tr("Похожее на пароли и токены скрыто (•••).", "Things that look like passwords and tokens are hidden (•••)."))
    if cut:
        parts.append(tr("⚠️ Показано не целиком. Если не уверен, отклони или ответь на Mac.",
                        "⚠️ Not shown in full. If unsure, deny or answer on the Mac."))
    return "\n".join(parts)


def new_tokens():
    """Жетоны кнопок запроса: {'allow': hex, 'deny': hex}. Живут только в памяти хука и в кнопках Telegram."""
    return {a: secrets.token_hex(16) for a in ANSWERS}


def keyboard(rid, tokens):
    # callback_data не длиннее 64 байт: cm2:<16>:<32> это 53
    return json.dumps({"inline_keyboard": [[
        {"text": tr("Разрешить", "Allow"), "callback_data": f"cm2:{rid}:{tokens['allow']}"},
        {"text": tr("Отклонить", "Deny"), "callback_data": f"cm2:{rid}:{tokens['deny']}"}]]})


def path(rid, ext):
    return os.path.join(DIR, f"{rid}.{ext}")


def read_json(p):
    try:
        with open(p) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def pending_for(sid, later=False):
    """Ждет ли сейчас какой-нибудь запрос этой сессии ответа из Telegram (тогда notify-hook туда не шлет). later: считать и
    запрос, который хук пришлет, когда ты отойдешь от Mac."""
    try:
        names = os.listdir(DIR)
    except OSError:
        return False
    cutoff = time.time() - HOOK_TIMEOUT
    for name in names:
        if name.endswith(".pending"):
            data = read_json(os.path.join(DIR, name))
            if data.get("sid") == sid and data.get("at", 0) > cutoff and (later or not data.get("later")):
                return True
    return False


def accept(cb, chat_id):
    """Нажатие, если оно годится: (rid, жетон кнопки) или None. Какая это кнопка, знает только ждущий хук."""
    m = DATA_RE.match(str(cb.get("data") or ""))
    msg = cb.get("message") or {}
    if not m or str((cb.get("from") or {}).get("id")) != chat_id or str((msg.get("chat") or {}).get("id")) != chat_id:
        return None
    rid = m.group(1)
    want = read_json(path(rid, "pending"))
    if not want or want.get("message_id") != msg.get("message_id"):
        return None
    return rid, m.group(2)


def poll_once(chat_id, timeout):
    """Один запрос getUpdates; разложить нажатия по файлам ответа. Вызывать под блокировкой.
    Без offset Telegram отдает все неподтвержденные обновления, поэтому свой offset между запусками не храним:
    после разбора сразу подтверждаем прочитанное. Сохраненный offset мог бы оказаться больше новых номеров
    (после недели тишины Telegram начинает их со случайного числа) и молча съесть нажатия."""
    reset_updates_once()
    # allowed_updates не передаем: Telegram запомнил бы его для бота насовсем (см. telegram.reset_updates)
    updates = telegram.call("getUpdates", wait=timeout + 15, timeout=timeout)
    last = None
    for u in updates:
        last = max(last or 0, u.get("update_id", 0))
        cb = u.get("callback_query")
        if not cb:
            continue
        got = accept(cb, chat_id)
        if got:
            rid, tok = got
            write_json(path(rid, "answer"), {"token": tok})
            text = tr("Ответ принят", "Answer received")
        else:
            text = tr("Этот запрос уже не ждёт ответа", "This request no longer needs an answer")
        with contextlib.suppress(telegram.TelegramError):
            telegram.call("answerCallbackQuery", callback_query_id=cb.get("id"), text=text)
    if last is not None:
        telegram.call("getUpdates", offset=last + 1, timeout=0)


def reset_updates_once():
    """Прежние версии оставили боту allowed_updates=["callback_query"]: один раз вернуть умолчание."""
    mark = os.path.join(DIR, "updates.reset")
    if os.path.exists(mark):
        return
    telegram.reset_updates()
    with contextlib.suppress(OSError):
        open(mark, "w").close()


@contextlib.contextmanager
def poll_lock():
    f = open(os.path.join(DIR, "poll.lock"), "a")
    try:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            yield False
            return
        yield True
    finally:
        f.close()


def answer_of(rid, tokens):
    """'allow' или 'deny', если в файле ответа жетон одной из кнопок этого запроса, иначе None."""
    tok = read_json(path(rid, "answer")).get("token")
    if not isinstance(tok, str):
        return None
    for answer in ANSWERS:
        if secrets.compare_digest(tok.encode(), tokens[answer].encode()):
            return answer
    return None


def session_status(sid):
    """Статус сессии из реестра Claude Code (waiting, busy, idle) или None, если ее там нет."""
    import claude_live
    for s in claude_live.live():
        if str(s.get("sessionId") or "").lower() == str(sid or "").lower():
            return s.get("status")
    return None


class Watch:
    """Ответили ли в терминале. Claude Code не снимает хук, когда на вопрос или разрешение ответили на Mac, и хук
    ждал бы до конца, а телефон все это время показывал бы вопрос. Пока висит диалог, сессия в статусе waiting;
    ушла из него после того, как была в нем, значит ответ уже дан."""

    def __init__(self, sid):
        self.sid = sid
        self.seen = False

    def answered(self):
        if not self.sid:
            return False
        status = session_status(self.sid)
        if status == "waiting":
            self.seen = True
            return False
        return self.seen and status is not None


# как часто смотреть, не отошел ли ты от Mac, пока запрос ждет этого
LOOK = 5
# сколько ждать, пока Claude Code покажет этот запрос на Mac
DIALOG_WAIT = 10


def wait_answer(rid, chat_id, deadline, tokens, phone=None, watch=None, blocking=False, ask=None,
                waits=lambda: True):
    """('allow' | 'deny', откуда) или (исход, None): 'back' (ты вернулся к Mac), 'gone' (ответили в терминале),
    'timeout', 'conflict'. tokens None: Telegram не ждем. phone: хеш запроса, который ждет ответа с телефона
    (remote_approve). watch: Watch этой сессии. blocking: пока хук ждет, агент свой диалог не показывает (Codex),
    поэтому, как только ты вернулся к Mac, хук уступает ему. ask: ты за Mac, Telegram пока молчит; когда отойдешь, а запрос
    еще висит, ask() пришлет его туда и вернет жетоны. waits() говорит, висит ли именно этот запрос."""
    tg = tokens is not None
    look, shown_by = 0, time.monotonic() + DIALOG_WAIT
    while True:
        if watch and watch.answered():
            return "gone", None
        if ask and not phone and not watch.seen and time.monotonic() >= shown_by:
            # запроса на Mac нет: на него уже ответили, или Claude Code покажет его только после этого хука (так бывает у
            # субагента в фоне). Дальше ждать значит держать его
            return "gone", None
        if ask and time.monotonic() >= look:
            look = time.monotonic() + LOOK
            status = session_status(watch.sid)
            if status is None and not phone:
                return "gone", None  # сессию закрыли
            if status == "waiting" and telegram.away():
                if not waits():
                    return "gone", None  # ответили раньше, чем мы заметили диалог, а ждет уже другой запрос
                tokens, ask = ask(), None
                tg = tokens is not None
        if blocking and not telegram.away():
            return "back", None
        if phone:
            answer = remote_approve.answer(rid, phone)
            if answer:
                return answer, "phone"
        if tg:
            answer = answer_of(rid, tokens)
            if answer:
                return answer, "telegram"
            if not telegram.away():
                if not phone:
                    return "back", None
                # к Mac вернулся, а телефон еще может ответить: Telegram больше не опрашиваем
                tg = False
                continue
        left = deadline - time.time()
        if left <= 1:
            return "timeout", None
        if not tg:
            time.sleep(1)
            continue
        with poll_lock() as mine:
            if mine:
                try:
                    poll_once(chat_id, int(min(2 if phone else POLL, left - 1)))
                    continue
                except telegram.TelegramConflict as e:
                    # бота опрашивает другая программа: не перебивать ее, ответ будет на Mac
                    log_error(str(e))
                    if not phone:
                        return "conflict", None
                    tg = False
                    continue
                except telegram.TelegramError as e:
                    # сеть пропала на минуту: ждем дальше, а не бросаем запрос
                    log_error(str(e))
                    time.sleep(3)
                    continue
        time.sleep(1)


def decision(answer, where="telegram"):
    d = {"behavior": answer}
    if answer == "deny":
        d["message"] = (tr("Пользователь отклонил запрос на телефоне", "The user denied the request on the phone")
                        if where == "phone" else
                        tr("Пользователь отклонил запрос в Telegram", "The user denied the request in Telegram"))
    return {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": d}}


def finale(outcome):
    return {"allow": tr("✅ Разрешено", "✅ Allowed"), "deny": tr("❌ Отклонено", "❌ Denied"),
            "back": tr("Ты вернулся к Mac — ответь там", "You're back at the Mac, answer there"),
            "timeout": tr("Время вышло — ответь на Mac", "Time's up, answer on the Mac"),
            "gone": tr("Ответ уже не нужен", "No answer needed anymore"),
            "error": tr("Не дождался ответа из-за ошибки — ответь на Mac", "Stopped waiting because of an error, answer on the Mac"),
            "conflict": tr("Этого бота опрашивает другая программа — ответь на Mac",
                           "Another program is polling this bot, answer on the Mac")}[outcome]


def finish(msg_id, text, outcome):
    with contextlib.suppress(telegram.TelegramError):
        telegram.call("editMessageText", chat_id=telegram.chat(), message_id=msg_id, parse_mode="HTML",
                      text=f"{text}\n\n{finale(outcome)}", disable_web_page_preview="true")


def session_title(payload):
    try:
        import notify
        return notify.session_title(payload.get("session_id"), payload.get("transcript_path"))
    except Exception:
        return ""


def still_asked(payload):
    try:
        import notify
        return notify.unanswered(payload.get("transcript_path"), str(payload.get("tool_name")), notify.agent_id(payload))
    except Exception:
        return True


def log_error(text):
    with contextlib.suppress(OSError):
        os.makedirs(os.path.dirname(DIR), exist_ok=True)
        with open(os.path.join(os.path.dirname(DIR), "errors.log"), "a") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} approve: {text}\n")


TRACE_KEEP = 100


def trace(payload, phone, tg):
    """Последние вызовы хука в notify/approve-trace.log: время, инструмент и куда ушел запрос. Без текста
    команды. По нему видно, вызывал ли Claude Code хук и почему запрос не ушел на телефон."""
    if not isinstance(payload, dict):
        return
    path = os.path.join(os.path.dirname(DIR), "approve-trace.log")
    line = json.dumps({"at": time.strftime("%Y-%m-%d %H:%M:%S"), "event": str(payload.get("hook_event_name")),
                       "tool": str(payload.get("tool_name")), "mode": str(payload.get("permission_mode") or ""),
                       "phone": bool(phone), "phone_ready": remote_approve.phone_ready(), "telegram": bool(tg)},
                      ensure_ascii=False)
    with contextlib.suppress(OSError):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        try:
            with open(path) as f:
                lines = f.read().splitlines()[-(TRACE_KEEP - 1):]
        except OSError:
            lines = []
        with open(path, "w") as f:
            f.write("\n".join(lines + [line]) + "\n")


def answerable(payload, questions=False):
    """Запрос, на который можно ответить не из терминала. Дешевые проверки: хук стоит на каждом запросе.
    questions: вопросы и план тоже (их понимает только телефон)."""
    if os.environ.get("MNRH_CHILD") == "1" or not isinstance(payload, dict):
        return False
    if payload.get("hook_event_name") != "PermissionRequest":
        return False
    tool = payload.get("tool_name")
    if tool in SKIP_TOOLS and not (questions and tool in (remote_approve.QUESTION, remote_approve.PLAN)):
        return False
    return bool(UUID_RE.match(str(payload.get("session_id") or "")))


def wanted(payload, later=False):
    """Брать ли этот запрос в Telegram сейчас. later: годится ли он туда, когда ты отойдешь от Mac."""
    if not answerable(payload):
        return False
    if not enabled() or not telegram.chat():
        return False
    if not later and not telegram.away():
        return False
    tok = telegram.token()
    if tok and telegram.shares_plugin_bot(tok):
        log_error("тот же бот у плагина Telegram для Claude Code, кнопки не шлю: заведи отдельного бота")
        return False
    return bool(tok)


class Gone(Exception):
    pass


def _gone(*_):
    raise Gone()


def hook(stdin=sys.stdin, out=sys.stdout, codex=False):
    """codex: хук Codex. Codex зовет его до своего диалога и ждет, поэтому на телефон запрос уходит, только когда
    тебя нет за Mac, а когда вернулся, хук уходит без решения и Codex спрашивает как обычно. У Claude Code диалог
    висит одновременно с хуком, поэтому телефон может ответить всегда, а запрос в Telegram ждет, пока ты отойдешь."""
    try:
        payload = json.load(stdin)
    except ValueError:
        return 0
    phone = answerable(payload, questions=True) and remote_approve.wanted(payload) and (not codex or telegram.away())
    tg = wanted(payload)
    trace(payload, phone, tg)
    # без статуса сессии не узнать, ответили ли на Mac, и в Telegram ушел бы уже ненужный запрос
    later = not tg and not codex and wanted(payload, later=True) and session_status(payload["session_id"]) is not None
    if not tg and not phone and not later:
        return 0
    deadline = time.time() + WAIT
    os.makedirs(DIR, exist_ok=True)
    rid = secrets.token_hex(8)
    chat_id = str(telegram.chat()) if tg or later else ""
    title = session_title(payload)
    text = message(payload, title, codex) if tg or later else ""
    tokens = msg_id = None
    outcome, where = "error", None
    want = got = None

    def ask_telegram():
        """Прислать запрос с кнопками и вернуть их жетоны. None, если Telegram недоступен, а телефон еще может ответить."""
        nonlocal msg_id
        made = new_tokens()
        try:
            sent = telegram.call("sendMessage", chat_id=chat_id, text=text, parse_mode="HTML",
                                 disable_web_page_preview="true", reply_markup=keyboard(rid, made))
        except telegram.TelegramError as e:
            if not phone:
                raise
            log_error(str(e))
            return None
        msg_id = sent.get("message_id")
        write_json(path(rid, "pending"), {"sid": payload["session_id"], "message_id": msg_id, "at": time.time()})
        return made

    # Claude Code снимает хук, если ответ пришел другим путем (в терминале или из приложения Claude)
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, _gone)
    try:
        if phone:
            tool = str(payload.get("tool_name") or "?")
            call = tool, payload.get("tool_input"), payload.get("cwd")
            # Codex таких предложений не присылает, а его ответ хука про них не знает
            offer = None if codex else allow_rules.offer(tool, payload.get("permission_suggestions"), lambda t: short(t) == (t, False))
            want = remote_approve.request(rid, payload, title, render,
                                          "\n".join(w for w in (guard_warning(*call), unsandboxed(*call)) if w),
                                          project_name(payload.get("cwd")), offer)
        if tg:
            tokens = ask_telegram()
        elif later:
            # notify-hook тоже ждет, пока ты отойдешь: по этой записи он оставит Telegram нам
            write_json(path(rid, "pending"), {"sid": payload["session_id"], "message_id": None, "at": time.time(), "later": True})
        outcome, where = wait_answer(rid, chat_id, deadline, tokens, want, Watch(payload.get("session_id")), blocking=codex,
                                     ask=ask_telegram if later else None, waits=lambda: still_asked(payload))
        if where == "phone":
            got, outcome = outcome, outcome["decision"]
    except Gone:
        outcome = "gone"
    except telegram.TelegramError as e:
        log_error(str(e))
    except OSError as e:
        log_error(f"remote: {e}")
    finally:
        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            signal.signal(sig, signal.SIG_DFL)
        for ext in ("pending", "answer"):
            with contextlib.suppress(OSError):
                os.remove(path(rid, ext))
        if phone:
            remote_approve.done(rid)
        if msg_id:
            finish(msg_id, text, outcome)
    if outcome in ("allow", "deny"):
        result = (remote_approve.decision(str(payload.get("tool_name")), payload.get("tool_input") or {}, got)
                  if where == "phone" else decision(outcome, where))
        if result:
            json.dump(result, out)
            out.write("\n")
    return 0


def hook_installed():
    import claude_settings
    try:
        return not claude_settings.missing(claude_settings.load(), claude_settings.rows("approve-hook"))
    except (OSError, ValueError):
        return False


def install_hook():
    """Поставить хук PermissionRequest, если его нет; остальное в settings.json не трогает."""
    import claude_settings
    try:
        added = claude_settings.update(
            lambda data: claude_settings.add_missing_hooks(data, claude_settings.rows("approve-hook")))
    except (OSError, ValueError) as e:
        print(tr(f"✗ {tilde(claude_settings.PATH)} не читается ({e}), хук не поставил: agentmeister setup",
                 f"✗ can't read {tilde(claude_settings.PATH)} ({e}), hook not installed: agentmeister setup"))
        return False
    if added:
        print(tr("✓ хук PermissionRequest → ", "✓ PermissionRequest hook → ") + tilde(claude_settings.PATH))
    return True


def describe():
    if not enabled():
        return tr("Разрешения из Telegram: выключены — agentmeister notify telegram approve on",
                  "Telegram approvals: off. agentmeister notify telegram approve on")
    tail = "" if hook_installed() else tr(" (хук PermissionRequest не стоит — agentmeister setup)",
                                          " (the PermissionRequest hook isn't installed: agentmeister setup)")
    return tr("Разрешения из Telegram: кнопки «Разрешить» и «Отклонить», когда ты не за Mac",
              "Telegram approvals: Allow and Deny buttons when you're away from the Mac") + tail


def main(args):
    value = args[0] if args else ""
    if value in ("on", "off") and telegram.closed():
        return 1
    if value == "on":
        if not telegram.configured():
            print(tr("Сначала подключи бота: agentmeister notify telegram", "Connect a bot first: agentmeister notify telegram"))
            return 1
        if telegram.shares_plugin_bot():
            print(tr("✗ Этот же бот настроен в плагине Telegram для Claude Code: кнопки читали бы его обновления и мешали"
                     " плагину. Заведи для agentmeister отдельного бота: agentmeister notify telegram setup",
                     "✗ The same bot is set up in the Telegram plugin for Claude Code: the buttons would read its updates "
                     "and get in the plugin's way. Create a separate bot for agentmeister: agentmeister notify telegram setup"))
            return 1
        write_switches(telegram_approve="on")
        install_hook()
        print(tr("Когда ты не за Mac, запросы разрешения приходят в Telegram с кнопками «Разрешить» и «Отклонить».",
                 "When you're away from the Mac, permission requests come to Telegram with Allow and Deny buttons."))
        print(tr(f"Если ты вернулся к Mac или прошло {WAIT // 60} мин, Claude спросит как обычно.",
                 f"If you're back at the Mac or {WAIT // 60} min pass, Claude asks as usual."))
        print(tr("Нажать кнопку может любой, у кого открыт твой Telegram. Выключить: agentmeister notify telegram approve off",
                 "Anyone with your Telegram open can press the button. Turn off: agentmeister notify telegram approve off"))
        return 0
    if value == "off":
        write_switches(telegram_approve="off")
        print(tr("Разрешения из Telegram выключены, Claude спрашивает только на Mac",
                 "Telegram approvals are off, Claude asks only on the Mac"))
        return 0
    print(describe())
    print("agentmeister notify telegram approve on | off")
    return 0 if not value else 2


if __name__ == "__main__":
    sys.exit(hook(codex="--codex" in sys.argv[1:]))

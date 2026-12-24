"""Чем закончился ход сессии Claude Code, если не ответом: его оборвала ошибка или лимит (хук StopFailure), или Claude
перестал ждать сброса лимита (уведомления quota_auto_resume_*). И чего сессия еще ждет после хода: фоновой работы и своих
расписаний (background_tasks и session_crons хука Stop).

Хук notify пишет ~/.cache/agentmeister/signals/<id сессии>.json, читают его приложение (SessionSignals.swift) и agentmeister
ps. Писать туда может и сама сессия из песочницы proxy, поэтому запись только показывают: на маршрут, строгость и права
она не влияет, а из текста ошибки убраны ссылки, разметка и управляющие символы.

  {"failed": {"at": время, "kind": limit|login|server|other, "code": код из хука, "text": текст ошибки,
              "resets": когда сбросится лимит, "wait": stale|disabled},
   "waits": {"at": время, "tasks": [{"type": вид, "name": что делает}],
             "crons": [{"name": запрос, "times": [ближайшие запуски], "recurring": повторяется ли}]}}
"""
import contextlib
import datetime
import json
import os
import re
import stat
import sys
import time
import unicodedata

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CACHE, UUID_RE, drop_proxy_tz, tr, write_json  # noqa: E402

FOLDER = os.path.join(CACHE, "signals")
KEEP = 7 * 86400
MAX_BYTES = 65536
TEXT = 300
# коды поля error хука StopFailure: что это значит простыми словами
CODES = {"rate_limit": ("сервер просит подождать", "server asks to wait"),
         "server_error": ("ошибка сервера", "server error"),
         "authentication_failed": ("нужно войти", "sign-in needed"),
         "oauth_org_not_allowed": ("организация не пускает этот аккаунт", "organization blocks this account"),
         "account_on_hold": ("аккаунт приостановлен", "account on hold"),
         "billing_error": ("проблема с оплатой", "billing problem"),
         "invalid_request": ("сервер не принял запрос", "request rejected"),
         "model_not_found": ("модель недоступна", "model unavailable"),
         "max_output_tokens": ("ответ слишком длинный", "reply too long"),
         "cloud_credential_error": ("нет доступа к облаку", "no cloud credentials"),
         "unknown": ("неизвестная ошибка", "unknown error")}
KINDS = {"rate_limit": "server", "server_error": "server", "authentication_failed": "login", "oauth_org_not_allowed": "login"}
WAITS = {"quota_auto_resume_stale": "stale", "quota_auto_resume_disabled": "disabled"}
# rate_limit бывает и просьбой сервера подождать ("API Error: Rate limit reached"): лимит подписки узнается по тексту
USAGE_LIMIT = re.compile(r"\busage limit\b|\b(?:hit|reached) your\b[^.\n]{0,40}\blimit\b|\blimit\b[^.\n]{0,40}\bresets\b", re.I)
DAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
MONTHS = ("jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec")
RESETS = re.compile(rf"\bresets\s+(?:at\s+|on\s+)?(?:(?P<day>{'|'.join(DAYS)})[a-z]*\.?,?\s+(?:at\s+)?)?"
                    rf"(?:(?P<month>{'|'.join(MONTHS)})[a-z]*\.?\s+(?P<date>\d{{1,2}})(?!\d|:)(?:,?\s+(?:at\s+)?)?)?"
                    r"(?:(?P<hour>\d{1,2})(?::(?P<minute>\d{2}))?\s*(?P<half>am|pm)?\b)?"
                    r"(?:\s*\((?P<zone>[^()]{1,60})\))?", re.I)
LINK = re.compile(r"(?:[a-z][a-z0-9+.-]*://|www\.)\S+|\b(?:[\w-]+\.)+[a-z]{2,}(?:[:/]\S*)?", re.I)


# MARK: разбор события


def clean(text, n=TEXT):
    """Текст ошибки пишет сессия: одной строкой, без ссылок, разметки и символов, которые меняют вид строки."""
    if not isinstance(text, str):
        return ""
    text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", text[:n * 10])
    text = "".join(" " if unicodedata.category(c)[0] in "CZ" else c for c in text)
    text = re.sub(r"[\[\]<>`*]|\(\s*\)", "", LINK.sub("", re.sub(r"\]\([^)]*\)", "]", text)))
    text = re.sub(r"\s+([.,;:])", r"\1", " ".join(text.split())).strip(" ·|:")
    return text if len(text) <= n else text[:n - 1] + "…"


def zone(name):
    from zoneinfo import ZoneInfo
    try:
        return ZoneInfo(name)
    except Exception:  # пояса нет, имя кривое или базы поясов не видно
        return None


def reset_time(text, now):
    """Когда сбросится лимит, из текста Claude Code: "resets 3:45pm", "resets Mon 12:00am", "resets Dec 1", в скобках
    бывает пояс. None, если не понять. Без пояса это часы сессии."""
    m = next((m for m in RESETS.finditer(text or "") if m["hour"] or m["date"]), None)
    if not m:
        return None
    hour, minute, half = int(m["hour"] or 0), int(m["minute"] or 0), (m["half"] or "").lower()
    if m["hour"] and not half and not m["minute"] or half and not 1 <= hour <= 12:
        return None
    if half:
        hour = hour % 12 + (12 if half == "pm" else 0)
    tz = zone(m["zone"]) if m["zone"] else None
    if m["zone"] and tz is None:
        return None
    here = datetime.datetime.fromtimestamp(now, tz)
    try:
        at = here.replace(hour=hour, minute=minute, second=0, microsecond=0)
        if m["month"]:
            at = at.replace(month=MONTHS.index(m["month"].lower()) + 1, day=int(m["date"]))
            if at.timestamp() < now - 86400:
                at = at.replace(year=at.year + 1)
        else:
            days = (DAYS.index(m["day"].lower()) - at.weekday()) % 7 if m["day"] else 0
            at += datetime.timedelta(days=days)
            if at.timestamp() <= now:
                at += datetime.timedelta(days=7 if m["day"] else 1)
        at = at.timestamp()
    except (ValueError, OverflowError):
        return None
    return at if now < at < now + 40 * 86400 else None


def failure(payload, now):
    """Обрыв хода из события StopFailure или из уведомления о том, что ждать сброса лимита Claude перестал. None: событие
    не об этом."""
    if payload.get("hook_event_name") == "Notification":
        wait = WAITS.get(payload.get("notification_type"))
        return {"at": now, "kind": "limit", "code": "rate_limit", "text": "", "wait": wait} if wait else None
    # agent_id: ошибка у субагента, ход самой сессии идет дальше
    if payload.get("hook_event_name") != "StopFailure" or payload.get("agent_id"):
        return None
    code = payload.get("error")
    code = code if isinstance(code, str) and code in CODES else "unknown"
    said = [t for t in (payload.get("last_assistant_message"), payload.get("error_details")) if isinstance(t, str) and t]
    failed = {"at": now, "kind": KINDS.get(code, "other"), "code": code, "text": clean(said[0]) if said else ""}
    raw = "\n".join(t[:2000] for t in said)
    if code == "rate_limit" and USAGE_LIMIT.search(raw):
        failed["kind"] = "limit"
        resets = reset_time(raw, now)
        if resets:
            failed["resets"] = resets
    return failed


# MARK: чего сессия ждет после хода


# вид работы из background_tasks и как его сосчитать: остальные виды зовем задачами
UNITS = {"shell": ("команду", "команды", "команд", "command", "commands"),
         "subagent": ("агента", "агентов", "агентов", "agent", "agents"),
         "teammate": ("агента", "агентов", "агентов", "agent", "agents"),
         "workflow": ("workflow", "workflow", "workflow", "workflow", "workflows"),
         "monitor": ("наблюдение", "наблюдения", "наблюдений", "monitor", "monitors"),
         "task": ("задачу", "задачи", "задач", "task", "tasks")}
OVER = {"completed", "failed", "killed", "stopped", "cancelled", "canceled", "done", "error"}
MANY = 50
FIRES = 10
# разовый запуск, чье время прошло, ждем еще столько: Claude Code мог быть занят
LATE = 300
FIELDS = ((0, 59), (0, 23), (1, 31), (1, 12), (0, 7))


def cron_field(text, low, high):
    """Числа одного поля cron: *, 5, 1-5, 1,3, */10, 9-18/3. None, если поле кривое."""
    out = set()
    for part in text.split(","):
        m = re.fullmatch(r"(?:\*|(\d{1,2})(?:-(\d{1,2}))?)(?:/(\d{1,2}))?", part)
        if not m:
            return None
        first = int(m[1]) if m[1] else low
        last = int(m[2]) if m[2] else high if not m[1] or m[3] else first
        step = int(m[3]) if m[3] else 1
        if not low <= first <= last <= high or not step:
            return None
        out.update(range(first, last + 1, step))
    return out


def fires(schedule, now, count=FIRES):
    """Ближайшие запуски по расписанию cron из пяти полей, в поясе сессии: в нем их считает и Claude Code."""
    parts = schedule.split() if isinstance(schedule, str) and len(schedule) < 200 else []
    sets = [cron_field(p, *limits) for p, limits in zip(parts, FIELDS)]
    if len(parts) != 5 or None in sets:
        return []
    minutes, hours, days, months, weekdays = sets
    weekdays = {d % 7 for d in weekdays}
    # заданы и число, и день недели: подходит любой из них
    either = not parts[2].startswith("*") and not parts[4].startswith("*")
    out, today = [], datetime.date.fromtimestamp(now)
    for shift in range(367):
        day = today + datetime.timedelta(days=shift)
        by_date, by_week = day.day in days, (day.weekday() + 1) % 7 in weekdays
        if day.month not in months or not (by_date or by_week if either else by_date and by_week):
            continue
        for hour in sorted(hours):
            for minute in sorted(minutes):
                at = time.mktime((day.year, day.month, day.day, hour, minute, 0, 0, 0, -1))
                if at > now:
                    out.append(at)
                    if len(out) == count:
                        return out
    return out


def waits(payload, now):
    """Чего ждет сессия после хода, из события Stop. None: Claude Code об этом не сказал (старая версия), и все идет как
    раньше."""
    tasks, crons = payload.get("background_tasks"), payload.get("session_crons")
    if payload.get("hook_event_name") != "Stop" or not isinstance(tasks, list) and not isinstance(crons, list):
        return None
    out = {"at": now, "tasks": [], "crons": []}
    for t in (tasks if isinstance(tasks, list) else [])[:MANY]:
        if not isinstance(t, dict) or str(t.get("status")).lower() in OVER:
            continue
        kind = t.get("type") if isinstance(t.get("type"), str) and t["type"] in UNITS else "task"
        said = (t.get(k) for k in ("description", "name", "command", "tool", "agent_type"))
        out["tasks"].append({"type": kind, "name": next((n for n in (clean(s, 80) for s in said) if n), "")})
    for c in (crons if isinstance(crons, list) else [])[:MANY]:
        if not isinstance(c, dict):
            continue
        again = c.get("recurring") is not False
        # разовый запуск, до которого у занятой сессии не дошли руки, еще впереди, а не через год
        times = fires(c.get("schedule"), now if again else now - LATE, FIRES if again else 1)
        if not again and times and times[0] > now + 300 * 86400:
            # срок прошел, пока шел длинный ход: в cron нет года, и следующий такой день был бы через год
            times = [now]
        if times:
            prompt = c.get("prompt") if isinstance(c.get("prompt"), str) else ""
            # <<autonomous-loop…>>: служебное имя, человеку оно ничего не скажет
            out["crons"].append({"name": "" if prompt.startswith("<<") else clean(prompt, 80), "times": times,
                                 "recurring": again, "key": prompt_key(prompt)})
    return out


def prompt_key(prompt):
    """По нему узнаем запрос, который пришел от расписания. Claude Code обрезает текст расписания до 1000 знаков."""
    import hashlib
    return hashlib.sha256(prompt.strip()[:900].encode(errors="replace")).hexdigest()[:16] if prompt.strip() else ""


# такими запросами Claude Code будит сессию сам: закончилась фоновая работа, сбросился лимит
OWN_PROMPTS = ("<task-notification", "Your claude.ai usage limit has reset")


def own_prompt(prompt, keys):
    """Запрос не от человека: его прислали фоновая работа или расписание сессии."""
    return isinstance(prompt, str) and (prompt.lstrip().startswith(OWN_PROMPTS) or prompt_key(prompt) in keys)


def next_fire(crons, now):
    """Ближайший запуск, который еще впереди, и чей он."""
    found = [(t, c) for c in crons for t in c["times"] if t > now - (0 if c["recurring"] else LATE)]
    return min(found, key=lambda f: f[0]) if found else (None, None)


def counted(n, forms):
    one, few, many, en_one, en_many = forms
    ru = one if n % 10 == 1 and n % 100 != 11 else few if n % 10 in (2, 3, 4) and n % 100 not in (12, 13, 14) else many
    return tr(f"{n} {ru}", f"{n} {en_one if n == 1 else en_many}")


def waiting_for(found, now=None):
    """"ждет 1 команду и 2 агентов, проснется в 14:30". Пусто: ждать нечего."""
    now = now or time.time()
    parts, groups = [], {}
    for t in found["tasks"]:
        groups[UNITS[t["type"]]] = groups.get(UNITS[t["type"]], 0) + 1
    if groups:
        names = [counted(n, forms) for forms, n in groups.items()]
        listed = names[0] if len(names) == 1 else ", ".join(names[:-1]) + tr(" и ", " and ") + names[-1]
        parts.append(tr(f"ждет {listed}", f"waits for {listed}"))
    at, cron = next_fire(found["crons"], now)
    if at:
        # повторяющийся запуск Claude Code сдвигает на случайное время
        about = tr("около", "about") if cron["recurring"] else tr("в", "at")
        parts.append(tr(f"проснется {about} {clock(at, now)}", f"wakes up {about} {clock(at, now)}"))
    return ", ".join(parts)


# MARK: файл сессии


def path(sid):
    return os.path.join(FOLDER, sid + ".json")


def read(sid):
    """Запись сессии или {}. Только обычный файл разумного размера: положить туда могла что угодно и сама сессия."""
    if not isinstance(sid, str) or not UUID_RE.fullmatch(sid):
        return {}
    try:
        fd = os.open(path(sid), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as f:
            info = os.fstat(fd)
            data = json.loads(f.read(MAX_BYTES)) if stat.S_ISREG(info.st_mode) and info.st_size <= MAX_BYTES else {}
    except (OSError, ValueError, RecursionError):
        return {}
    return data if isinstance(data, dict) else {}


def forget(sid):
    with contextlib.suppress(OSError):
        if not os.path.islink(FOLDER):
            os.remove(path(sid))


def prune(now):
    """Убрать записи старше недели. Папку сессия могла подменить ссылкой на чужую, а хук другой сессии идет вне песочницы:
    смотрим только в саму папку и удаляем только записи."""
    try:
        folder = os.open(FOLDER, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        return
    try:
        for name in os.listdir(folder):
            with contextlib.suppress(OSError):
                if UUID_RE.fullmatch(name.partition(".json")[0]) and os.stat(name, dir_fd=folder, follow_symlinks=False).st_mtime < now - KEEP:
                    os.unlink(name, dir_fd=folder)
    finally:
        os.close(folder)


def note(payload, now=None):
    """Событие хука Claude Code: запомнить обрыв хода или забыть прежний, если работа пошла дальше."""
    now = now or time.time()
    sid, event = payload["session_id"], payload.get("hook_event_name")
    if os.path.islink(FOLDER):  # подменила сессия: в чужой папке ничего не пишем и не удаляем
        return
    failed = failure(payload, now)
    if event == "UserPromptSubmit":
        prune(now)
    found = waits(payload, now)
    if not failed and event not in ("UserPromptSubmit", "Stop") and payload.get("notification_type") != "quota_auto_resume_fired":
        return
    before = read(sid)
    if event == "Stop":
        # key нужен только самому хуку (notify), в запись для показа он не идет
        kept = found and {"at": now, "tasks": found["tasks"], "crons": [{k: c[k] for k in ("name", "times", "recurring")} for c in found["crons"]]}
        kept = kept if kept and (kept["tasks"] or kept["crons"]) else None
    else:
        # расписания живут и после нового запроса, и после обрыва
        kept = before.get("waits")
    record = {k: v for k, v in (("failed", failed), ("waits", kept)) if v}
    if record:
        os.makedirs(FOLDER, exist_ok=True)
        write_json(path(sid), record)
    elif before or os.path.lexists(path(sid)):
        forget(sid)


# MARK: что показать


def number(value):
    """Время из записи или реестра: секунды или миллисекунды."""
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and 0 < value < 1e14 else 0


def failed(session):
    """Обрыв, который еще в силе у сессии из реестра Claude Code, или None. Работа, начатая после него, или новый процесс
    сессии его отменяют."""
    found = read(session.get("sessionId")).get("failed")
    at = number(found.get("at")) if isinstance(found, dict) else 0
    if not at or at > time.time() + 60:
        return None
    status, since = session.get("status"), number(session.get("statusUpdatedAt")) / 1000
    if status == "waiting" or status == "busy" and at < since or at < number(session.get("startedAt")) / 1000:
        return None
    code = found.get("code") if found.get("code") in CODES else "unknown"
    out = {"at": at, "code": code, "text": clean(found.get("text")),
           "kind": "limit" if code == "rate_limit" and found.get("kind") == "limit" else KINDS.get(code, "other")}
    if number(found.get("resets")):
        out["resets"] = found["resets"]
    if found.get("wait") in WAITS.values():
        out["wait"] = found["wait"]
    return out


def pending(session):
    """Чего ждет свободная сессия из реестра Claude Code, в виде waits, или None."""
    found = read(session.get("sessionId")).get("waits")
    at = number(found.get("at")) if isinstance(found, dict) else 0
    if not at or at > time.time() + 60 or at < number(session.get("startedAt")) / 1000 or session.get("status") not in ("idle", "shell"):
        return None
    tasks = [{"type": t["type"], "name": clean(t.get("name"), 80)} for t in listed(found.get("tasks"))
             if isinstance(t.get("type"), str) and t["type"] in UNITS]
    crons = [{"name": clean(c.get("name"), 80), "recurring": c.get("recurring") is not False,
              "times": [t for t in c["times"][:FIRES] if number(t) and t < at + 367 * 86400]}
             for c in listed(found.get("crons")) if isinstance(c.get("times"), list)]
    return {"at": at, "tasks": tasks, "crons": crons}


def listed(value):
    return [x for x in value[:MANY] if isinstance(x, dict)] if isinstance(value, list) else []


def own_zone():
    """Пояс самого Mac: у сессии через proxy TZ страны выхода, а время в уведомлении читают на этом Mac."""
    env = drop_proxy_tz(dict(os.environ))
    if env.get("TZ") == os.environ.get("TZ"):
        return None
    name = env.get("TZ") or os.path.realpath("/etc/localtime").partition("/zoneinfo/")[2]
    return zone(name) if name else None


def clock(at, now=None):
    """15:45, завтра и дальше с днем недели, через неделю с датой."""
    tz = own_zone()
    at, today = (datetime.datetime.fromtimestamp(t, tz) for t in (at, now or time.time()))
    days = (at.date() - today.date()).days
    if days <= 0:
        return f"{at:%H:%M}"
    if days < 7:
        ru = ("пн", "вт", "ср", "чт", "пт", "сб", "вс")[at.weekday()]
        return f"{tr(ru, DAYS[at.weekday()].capitalize())} {at:%H:%M}"
    return f"{tr(f'{at:%d.%m}', f'{MONTHS[at.month - 1].capitalize()} {at.day}')} {at:%H:%M}"


def reason(found, now=None):
    """Причина обрыва простыми словами: лимит до 15:45, нужно войти, ошибка сервера."""
    now = now or time.time()
    if found["kind"] != "limit":
        return tr(*CODES[found["code"]])
    if found.get("wait") == "stale" or (found.get("resets") or now + 1) <= now:
        return tr("лимит сброшен, можно продолжать", "limit reset, ready to continue")
    if found.get("wait") == "disabled":
        return tr("больше не ждет сброса лимита", "stopped waiting for the limit")
    if found.get("resets"):
        return tr(f"лимит до {clock(found['resets'], now)}", f"limit until {clock(found['resets'], now)}")
    return tr("кончился лимит", "usage limit reached")


def message(found, now=None):
    """Заголовок и текст уведомления об обрыве."""
    if found.get("wait") == "stale":
        return tr("Ждет тебя", "Waiting for you"), tr("Лимит сбросился, пока Mac спал. Нажми Enter, и Claude продолжит",
                                                      "The limit reset while the Mac slept. Press Enter and Claude continues")
    if found.get("wait") == "disabled":
        return tr("Ждет тебя", "Waiting for you"), tr("Claude больше не ждет сброса лимита и сам не продолжит",
                                                      "Claude stopped waiting for the limit and won't continue by itself")
    why, left = reason(found, now), (found.get("resets") or 0) - (now or time.time())
    # текст о лимите называет время в поясе сессии, поэтому о лимите говорим своими словами. Дальше суток Claude Code сброса
    # не ждет
    if found["kind"] == "limit" and left > 0:
        body = tr("После сброса Claude Code обычно продолжает сам, если Mac не спит",
                  "After the reset Claude Code usually continues by itself if the Mac is awake") if left < 86400 else tr(
                  "Переписка на месте. Повтори запрос после сброса", "The conversation is intact. Retry after the reset")
    else:
        body = found["text"] or tr("Claude остановился и ждет тебя", "Claude stopped and is waiting for you")
    return tr(f"Ход оборвался, {why}", f"Turn cut off, {why}"), body

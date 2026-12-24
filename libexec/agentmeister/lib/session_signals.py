"""Чем закончился ход сессии Claude Code, если не ответом: его оборвала ошибка или лимит (хук StopFailure), или Claude
перестал ждать сброса лимита (уведомления quota_auto_resume_*).

Хук notify пишет ~/.cache/agentmeister/signals/<id сессии>.json, читают его приложение (SessionSignals.swift) и agentmeister
ps. Писать туда может и сама сессия из песочницы proxy, поэтому запись только показывают: на маршрут, строгость и права
она не влияет, а из текста ошибки убраны ссылки, разметка и управляющие символы.

  {"failed": {"at": время, "kind": limit|login|server|other, "code": код из хука, "text": текст ошибки,
              "resets": когда сбросится лимит, "wait": stale|disabled}}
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
    if failed:
        os.makedirs(FOLDER, exist_ok=True)
        write_json(path(sid), {"failed": failed})
    elif event in ("UserPromptSubmit", "Stop") or payload.get("notification_type") == "quota_auto_resume_fired":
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

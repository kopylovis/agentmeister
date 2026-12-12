"""Запросы разрешения Claude Code на телефон через приложение Agentmeister (remote/PROTOCOL.md, раздел 8).

Хук PermissionRequest (тот же agentmeister approve-hook, что и для Telegram) кладет запрос файлом в REQ_DIR.
Приложение на Mac читает его, показывает телефону и пишет ответ телефона в ANSWERS_DIR.

Хук идет в песочнице proxy вместе с агентом, поэтому:
- ANSWERS_DIR сессиям закрыт на запись (proxy.sandbox_profile_lines), ответ за телефон агент не впишет;
- файл запроса агент переписать может. Поэтому хук помнит запрос сам, а ответ годится, только если в нем
  хеш того же запроса: приложение считает хеш по тексту, который показало телефону. Подмененный текст дает
  другой хеш, и хук такой ответ не берет.

Вкладки напрямую и Antigravity идут без песочницы и могут вписать ответ сами, как и прочитать любые секреты
пользователя. Это известное ограничение, как и для папки remote.
"""
import contextlib
import hashlib
import json
import os
import re
import time

from mnrhlib import CACHE, REMOTE_ANSWERS_DIR, UUID_RE, write_json

REQ_DIR = os.path.join(CACHE, "remote", "requests")
ANSWERS_DIR = REMOTE_ANSWERS_DIR
STATE = os.path.join(ANSWERS_DIR, "state.json")
# приложение переписывает state.json раз в 10 секунд, пока мост включен
STATE_FRESH = 60
RID_RE = re.compile(r"^[0-9a-f]{16}$")
DECISIONS = ("allow", "deny")


def _read(p):
    try:
        with open(p) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def phone_ready(now=None):
    """Мост в приложении включен и сопряжен хотя бы один телефон."""
    s = _read(STATE)
    at = s.get("at")
    if not isinstance(at, (int, float)) or abs((now or time.time()) - at) > STATE_FRESH:
        return False
    return s.get("on") is True and isinstance(s.get("phones"), int) and s["phones"] > 0


def digest(rid, sid, tool, text, note, warning, project):
    """Хеш того, что показано телефону. Тот же счет в приложении: RemoteApprovals.digest."""
    parts = ["agentmeister-approval/1", rid, sid, tool, text, note, warning, project]
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()


def request(rid, payload, title, render, warning, project):
    """Положить запрос для приложения. Возвращает хеш, который ждет хук."""
    tool = str(payload.get("tool_name") or "?")
    text, note, cut = render(tool, payload.get("tool_input"))
    sid = str(payload.get("session_id"))
    req = {"rid": rid, "sid": sid, "tool": tool, "text": text, "note": note, "cut": bool(cut), "warning": warning,
           "project": project, "title": title, "agent": str(payload.get("agent_type") or ""), "at": time.time()}
    os.makedirs(REQ_DIR, exist_ok=True)
    write_json(os.path.join(REQ_DIR, f"{rid}.json"), req)
    return digest(rid, sid, tool, text, note, warning, project)


def answer(rid, want):
    """'allow' или 'deny', если приложение ответило на этот самый запрос, иначе None."""
    a = _read(os.path.join(ANSWERS_DIR, f"{rid}.json"))
    if a.get("decision") not in DECISIONS or not isinstance(a.get("hash"), str):
        return None
    import secrets
    return a["decision"] if secrets.compare_digest(a["hash"].encode(), want.encode()) else None


def done(rid):
    """Запрос больше не ждет: приложение увидит, что файла нет, и уберет его с телефона."""
    with contextlib.suppress(OSError):
        os.remove(os.path.join(REQ_DIR, f"{rid}.json"))


def wanted(payload):
    if not isinstance(payload, dict) or not UUID_RE.match(str(payload.get("session_id") or "")):
        return False
    return phone_ready()

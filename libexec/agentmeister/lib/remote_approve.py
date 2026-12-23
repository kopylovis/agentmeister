"""Запросы разрешения Claude Code на телефон через приложение Agentmeister (remote/PROTOCOL.md, раздел 8).

Хук PermissionRequest (тот же agentmeister approve-hook, что и для Telegram) кладет запрос файлом в REQ_DIR.
Приложение на Mac читает его, показывает телефону и пишет ответ телефона в ANSWERS_DIR.

Хук идет в песочнице proxy вместе с агентом, поэтому:
- ANSWERS_DIR сессиям закрыт на запись (proxy_sandbox.sandbox_profile_lines), ответ за телефон агент не впишет;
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

import allow_rules
from mnrhlib import CACHE, REMOTE_ANSWERS_DIR, UUID_RE, write_json

REQ_DIR = os.path.join(CACHE, "remote", "requests")
ANSWERS_DIR = REMOTE_ANSWERS_DIR
STATE = os.path.join(ANSWERS_DIR, "state.json")
# приложение переписывает state.json раз в 10 секунд, пока мост включен
STATE_FRESH = 60
RID_RE = re.compile(r"^[0-9a-f]{16}$")
DECISIONS = ("allow", "deny")
# Вопрос и план идут только на телефон: в Telegram их кнопками не ответить
QUESTION, PLAN = "AskUserQuestion", "ExitPlanMode"
# в байтах, как и пределы приложения (RemoteApproval.parse): русский текст вдвое длиннее числа своих букв
PLAN_SHOW = 15000
NOTE_MAX, WARNING_MAX, PROJECT_MAX, TITLE_MAX, AGENT_MAX = 2000, 1000, 200, 300, 100
ANSWER_MAX = 2000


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


def phone_push(now=None):
    """Push приложения Agentmeister доходит хотя бы до одного телефона: тогда Tossling о тех же событиях молчит."""
    s = _read(STATE)
    at = s.get("at")
    if not isinstance(at, (int, float)) or abs((now or time.time()) - at) > STATE_FRESH:
        return False
    return s.get("on") is True and isinstance(s.get("push"), int) and s["push"] > 0


def digest(rid, sid, tool, text, note, warning, project):
    """Хеш того, что показано телефону. Тот же счет в приложении: RemoteApprovals.digest."""
    parts = ["agentmeister-approval/1", rid, sid, tool, text, note, warning, project]
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()


def digest2(rid, sid, tool, text, note, warning, project, cut, title, agent):
    """Хеш v2: и то, обрезан ли текст, и название сессии, и агент. Тот же счет в приложении:
    RemoteApproval.digest2, ответ несет его в hash2 рядом с прежним hash."""
    parts = ["agentmeister-approval/2", rid, sid, tool, text, note, warning, project, "1" if cut else "0", title, agent]
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()


def digest3(rid, sid, tool, text, note, warning, project, cut, title, agent, destination, rules):
    """Хеш v3: ответ "да, и больше не спрашивать". К показанному добавлены место и сами правила строками, как их видел
    пользователь. Тот же счет в приложении: RemoteApproval.digest3, ответ несет его в hash3."""
    parts = ["agentmeister-approval/3", rid, sid, tool, text, note, warning, project, "1" if cut else "0", title, agent,
             destination, *rules]
    return hashlib.sha256("\0".join(parts).encode()).hexdigest()


def questions_of(inp):
    """Вопросы AskUserQuestion в том виде, в каком их покажет телефон: только нужные поля, строки."""
    out = []
    for q in (inp or {}).get("questions") or []:
        if not isinstance(q, dict) or not isinstance(q.get("question"), str):
            continue
        opts = [{"label": str(o.get("label") or ""), "description": str(o.get("description") or "")}
                for o in q.get("options") or [] if isinstance(o, dict) and o.get("label")]
        out.append({"question": q["question"], "header": str(q.get("header") or ""), "options": opts,
                    "multiSelect": bool(q.get("multiSelect"))})
    return out


def fit(text, limit):
    """Не больше limit байт UTF-8: столько примет приложение, а запрос длиннее оно не покажет совсем."""
    data = str(text or "").encode("utf-8", "replace")
    return data[:limit].decode("utf-8", "ignore")


def shown(tool, inp, render):
    """(text, note, cut): что увидит телефон. У вопроса text это JSON вопросов, у плана сам план."""
    inp = inp if isinstance(inp, dict) else {}
    if tool == QUESTION:
        return json.dumps(questions_of(inp), ensure_ascii=False, sort_keys=True, separators=(",", ":")), "", False
    if tool == PLAN:
        plan = str(inp.get("plan") or "")
        text = fit(plan, PLAN_SHOW)
        return text, "", len(text) < len(plan)
    return render(tool, inp, private=True)


def request(rid, payload, title, render, warning, project, offer=None):
    """Положить запрос для приложения. Возвращает хеши, которые ждет хук: (v1, v2, [(v3, запись правила)]).
    offer: какие правила можно записать вместе с ответом (allow_rules.offer). К запросу с предупреждением, показанному
    не целиком или с невидимыми знаками их не прикладываем."""
    tool = str(payload.get("tool_name") or "?")
    text, note, cut = shown(tool, payload.get("tool_input"), render)
    note, warning, project, title = fit(note, NOTE_MAX), fit(warning, WARNING_MAX), fit(project, PROJECT_MAX), fit(title, TITLE_MAX)
    sid = str(payload.get("session_id"))
    req = {"rid": rid, "sid": sid, "tool": tool, "text": text, "note": note, "cut": bool(cut), "warning": warning,
           "project": project, "title": title, "agent": fit(payload.get("agent_type"), AGENT_MAX), "at": time.time()}
    grants = []
    # невидимые знаки в самой команде: показано не то, что выполнится
    plain = all(c.isprintable() or c in "\n\t" for c in text + note)
    if offer and plain and not cut and not warning and tool not in (QUESTION, PLAN):
        rules = [allow_rules.text(r) for r in offer["rules"]]
        req["offer"] = {"rules": rules, "destinations": offer["destinations"]}
        grants = [(digest3(rid, sid, tool, text, note, warning, project, req["cut"], title, req["agent"], where, rules),
                   allow_rules.update(offer["rules"], where)) for where in offer["destinations"]]
    os.makedirs(REQ_DIR, exist_ok=True)
    write_json(os.path.join(REQ_DIR, f"{rid}.json"), req)
    return (digest(rid, sid, tool, text, note, warning, project),
            digest2(rid, sid, tool, text, note, warning, project, req["cut"], title, req["agent"]), grants)


def answer(rid, want):
    """Ответ приложения на этот самый запрос: {'decision', 'grant'?, 'answers'?, 'message'?} или None. want: хеши из
    request или строка v1 (host_run). Ответ с hash2 сверяется по v2, без него (приложение старее) по v1. Ответ с
    правилом несет hash3: правило хук берет свое, из памяти, а по хешу узнает, что показано и выбрано именно оно."""
    a = _read(os.path.join(ANSWERS_DIR, f"{rid}.json"))
    if a.get("decision") not in DECISIONS or not isinstance(a.get("hash"), str):
        return None
    import secrets
    want1, want2, grants = (want, None, []) if isinstance(want, str) else want
    grant = None
    if "hash3" in a:
        got = str(a["hash3"]).encode()
        grant = next((g for h, g in grants if secrets.compare_digest(got, h.encode())), None)
        if not grant or a["decision"] != "allow":
            return None
    elif want2 and isinstance(a.get("hash2"), str):
        if not secrets.compare_digest(a["hash2"].encode(), want2.encode()):
            return None
    elif not secrets.compare_digest(a["hash"].encode(), want1.encode()):
        return None
    out = {"decision": a["decision"]}
    if grant:
        out["grant"] = grant
    if isinstance(a.get("answers"), dict):
        out["answers"] = {str(k): str(v)[:ANSWER_MAX] for k, v in a["answers"].items() if isinstance(v, str)}
    if isinstance(a.get("message"), str) and a["message"].strip():
        out["message"] = a["message"].strip()[:ANSWER_MAX]
    return out


def decision(tool, inp, got):
    """Решение хука PermissionRequest по ответу с телефона. У вопроса ответы идут в updatedInput.answers
    (вопрос → выбранная подпись или свой текст), у плана отказ несет пояснение. Правило, с которым разрешили, идет в
    updatedPermissions: записывает его сам Claude Code."""
    from mnrhlib import tr
    d = {"behavior": got["decision"]}
    if tool == QUESTION and got["decision"] == "allow":
        asked = {q["question"] for q in questions_of(inp)}
        answers = {k: v for k, v in (got.get("answers") or {}).items() if k in asked and v.strip()}
        if not answers:
            return None
        d["updatedInput"] = dict(inp, answers=answers)
    elif got["decision"] == "allow" and got.get("grant"):
        d["updatedPermissions"] = [got["grant"]]
    elif got["decision"] == "deny":
        d["message"] = got.get("message") or (
            tr("Пользователь отклонил план на телефоне", "The user rejected the plan on the phone") if tool == PLAN else
            tr("Пользователь отклонил запрос на телефоне", "The user denied the request on the phone"))
    return {"hookSpecificOutput": {"hookEventName": "PermissionRequest", "decision": d}}


def done(rid):
    """Запрос больше не ждет: приложение увидит, что файла нет, и уберет его с телефона."""
    with contextlib.suppress(OSError):
        os.remove(os.path.join(REQ_DIR, f"{rid}.json"))


def wanted(payload):
    if not isinstance(payload, dict) or not UUID_RE.match(str(payload.get("session_id") or "")):
        return False
    return phone_ready()

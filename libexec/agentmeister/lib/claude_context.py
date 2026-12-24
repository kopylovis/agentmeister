"""Выжимка сохраненной сессии Claude Code для Codex: последняя сводка /compact, план, измененные файлы и последние
сообщения. Обратная сторона codex_context.py. Всю переписку не отдаем: она уходит другому поставщику, а для продолжения
хватает конца. Команду может запустить и Codex из своей песочницы, поэтому на диск она ничего не пишет."""
import argparse
import json
import os
import re
import sys
import time

import claude_search
from mnrhlib import UUID_RE, project_root, tr, whole
from session_store import META_TITLES, PROJECTS, add_meta, by_id, encode, entry

SECTIONS = ("sessions", "read")
SESSIONS = 30
# вместе с заголовками меньше 16 тысяч символов: выжимка целиком входит в первый запрос Codex
SUMMARY, PLAN, FILES, TALK, MESSAGE = 5500, 2500, 2500, 4500, 1500
PATH, LINE = 300, 160
EDITS = {"Edit": "file_path", "MultiEdit": "file_path", "Write": "file_path", "NotebookEdit": "notebook_path"}
META = tuple(f'"{kind}"'.encode() for kind in META_TITLES)
# вокруг сводки Claude Code пишет указания самому себе: продолжать без вопросов и читать всю переписку. Codex они не нужны
HEAD = re.compile(r"\AThis session is being continued from a previous conversation[^\n]*\n+(?:Summary:\s*)?")
TAIL = re.compile(r"\n+(?:If you need specific details from before compaction|(?:Please )?[Cc]ontinue the conversation from where).*\Z", re.S)


def cut(text, limit):
    """Начало и конец длинного текста: в начале сводки задача, в конце то, на чем остановились."""
    text = text.strip()
    if len(text) <= limit:
        return text
    mark = "\n…\n"
    head = (limit - len(mark)) * 2 // 3
    return text[:head].rstrip() + mark + text[-(limit - len(mark) - head):].lstrip()


def records(path, wanted):
    with open(path, "rb") as f:
        for raw in f:
            if not wanted(raw):
                continue
            try:
                record = json.loads(raw.decode("utf-8", "replace"))
            except (ValueError, RecursionError):
                continue
            if isinstance(record, dict):
                yield raw, record


def blocks(record, kind):
    message = record.get("message")
    content = message.get("content") if isinstance(message, dict) else None
    return [b for b in content if isinstance(b, dict) and b.get("type") == kind] if isinstance(content, list) else []


def result_text(block):
    content = block.get("content")
    if isinstance(content, list):
        content = " ".join(str(b.get("text") or "") for b in content if isinstance(b, dict))
    return content if isinstance(content, str) else ""


class Digest:
    def __init__(self):
        self.meta = {"cwd": None, "branch": None, "custom": None, "ai": None, "prompt": None, "answered": False}
        self.branch, self.summary, self.plan = None, "", ""
        self.talk = []
        self.edits = []
        self.failed = set()
        self.todos, self.tasks, self.creating = [], {}, {}

    def add(self, raw, record):
        if any(kind in raw for kind in META):
            add_meta(self.meta, raw)
        if record.get("isSidechain"):
            return
        if isinstance(record.get("gitBranch"), str) and record["gitBranch"]:
            self.branch = whole(record["gitBranch"])
        for block in blocks(record, "tool_result"):
            self.result(block)
        if record.get("type") == "assistant":
            self.meta["answered"] = True
            for block in blocks(record, "tool_use"):
                self.tool(block)
        message = record.get("message")
        if isinstance(message, dict) and message.get("model") == "<synthetic>":
            return  # не ответ Claude, а сообщение самого Claude Code: лимит кончился, ошибка сервера
        for role, text in claude_search.extract(record):
            text = whole(text)
            if role == "summary":
                self.summary, self.talk = TAIL.sub("", HEAD.sub("", text)).strip(), []
            elif role == "claude" or role == "user" and not text.startswith("[Request interrupted"):
                self.talk.append(("Claude" if role == "claude" else "User", text))

    def result(self, block):
        use = block.get("tool_use_id")
        if block.get("is_error"):
            self.failed.add(use)
        elif use in self.creating:
            made = re.search(r"#(\d+)", result_text(block))
            number = made[1] if made else str(len(self.tasks) + 1)
            self.tasks[number] = {"text": self.creating.pop(use), "status": "pending"}

    def tool(self, block):
        name, args = block.get("name"), block.get("input")
        if not isinstance(args, dict):
            return
        if name in EDITS:
            self.edit(block)
        elif name == "ExitPlanMode" and isinstance(args.get("plan"), str):
            self.plan = whole(args["plan"])
        elif name == "TodoWrite" and isinstance(args.get("todos"), list):
            self.todos = [(str(t.get("status") or ""), whole(t["content"])) for t in args["todos"]
                          if isinstance(t, dict) and isinstance(t.get("content"), str)]
        elif name == "TaskCreate" and isinstance(args.get("subject"), str):
            self.creating[block.get("id")] = whole(args["subject"])
        elif name == "TaskUpdate" and str(args.get("taskId")) in self.tasks:
            task = self.tasks[str(args["taskId"])]
            task["status"] = str(args.get("status") or task["status"])
            if isinstance(args.get("subject"), str):
                task["text"] = whole(args["subject"])

    def edit(self, block):
        path = block["input"].get(EDITS[block["name"]])
        if isinstance(path, str) and path:
            self.edits.append((block.get("id"), whole(path)))

    def files(self, cwd):
        """Измененные файлы, последние первыми, от папки сессии. Правка, которая не прошла, не считается."""
        found = dict.fromkeys(path for use, path in reversed(self.edits) if use not in self.failed)
        base = cwd.rstrip("/") + "/" if cwd else None
        found = [p[len(base):] if base and p.startswith(base) else p for p in found]
        return [line(p) if len(p) <= PATH else "…" + line(p[-PATH:]) for p in found]

    def steps(self):
        tasks = [(t["status"], t["text"]) for t in self.tasks.values() if t["status"] != "deleted"]
        return [f"- [{line(status)}] {line(text)}" for status, text in tasks or self.todos]

    def text(self, cwd):
        out = []
        if self.summary:
            out.append("## Last summary\n" + cut(self.summary, SUMMARY))
        plan = "\n\n".join(part for part in (self.plan.strip(), "\n".join(self.steps())) if part)
        if plan:
            out.append("## Plan\n" + cut(plan, PLAN))
        files = self.files(cwd)
        if files:
            out.append("## Changed files, latest first\n" + fit(files, FILES))
        if self.talk:
            out.append("## Last messages\n" + self.last_messages())
        return "\n\n".join(out)

    def last_messages(self):
        out, room = [], TALK
        for role, text in reversed(self.talk):
            text = role + ": " + cut(text, MESSAGE)
            if out and len(text) > room:
                break
            out.append(text)
            room -= len(text) + 2
        return "\n\n".join(reversed(out))


def line(text):
    return " ".join(str(text or "").split())


def fit(lines, limit):
    out = []
    for line in lines:
        if out and limit < len(line) + 1:
            return "\n".join(out) + f"\n… {len(lines) - len(out)} more"
        out.append(line)
        limit -= len(line) + 1
    return "\n".join(out)


def digest(path):
    found = Digest()
    # строки служебных записей и вложений разбирать незачем, а в больших сессиях их сотни мегабайт
    for raw, record in records(path, lambda raw: b'"message"' in raw or any(kind in raw for kind in META)):
        found.add(raw, record)
    # правки субагентов лежат в их переписках рядом
    for agent in claude_search.agent_files(path).values():
        for _, record in records(agent, lambda raw: b'"file_path"' in raw or b'"notebook_path"' in raw or b'"is_error":true' in raw):
            for block in blocks(record, "tool_use"):
                if block.get("name") in EDITS and isinstance(block.get("input"), dict):
                    found.edit(block)
            found.failed.update(b.get("tool_use_id") for b in blocks(record, "tool_result") if b.get("is_error"))
    return found


def read_session(sid):
    if not isinstance(sid, str) or not UUID_RE.fullmatch(sid):
        raise ValueError(tr("read нужен полный UUID сессии Claude Code", "read requires a full Claude Code session UUID"))
    saved = next(iter(by_id(sid, meta=False)), None)
    if saved is None:
        raise ValueError(tr(f"сессии {sid} нет", f"no session {sid}"))
    found = digest(saved["path"])
    if not found.meta["answered"]:
        raise ValueError(tr("в этой сессии Claude еще не ответил", "Claude hasn't answered in this session yet"))
    title = found.meta["custom"] or found.meta["ai"] or found.meta["prompt"]
    return {"session": sid, "title": line(title)[:LINE], "cwd": saved["cwd"], "branch": line(found.branch)[:LINE] or None,
            "text": found.text(saved["cwd"])}


def project_sessions(cwd):
    """Сессии папки с ответом Claude, новые первыми: строки «UUID  дата  название»."""
    folders = {os.path.join(PROJECTS, encode(p)) for p in (cwd, os.path.realpath(cwd), project_root(cwd))}
    found = []
    for folder in folders:
        try:
            names = os.listdir(folder)
        except OSError:
            continue
        for name in names:
            path = os.path.join(folder, name)
            if name.endswith(".jsonl") and UUID_RE.fullmatch(name[:-6]) and os.path.isfile(path) and not os.path.islink(path):
                found.append((os.path.getmtime(path), path))
    out = []
    for at, path in sorted(found, reverse=True):
        s = entry(path)
        if s["answered"] is False:
            continue
        stamp = time.strftime("%Y-%m-%d %H:%M", time.localtime(at))
        out.append(f"{s['id']}  {stamp}  {line(s['title'])[:LINE]}")
        if len(out) == SESSIONS:
            break
    return "\n".join(out)


def context(args):
    if args["section"] == "sessions":
        return {"text": project_sessions(os.path.abspath(os.path.expanduser(args.get("project") or os.getcwd())))}
    return read_session(args.get("session"))


def main():
    parser = argparse.ArgumentParser(prog="agentmeister claude-context", description=tr(
        "Сессии Claude Code для продолжения в Codex. sessions: сессии папки. read <UUID>: последняя сводка, план, "
        "измененные файлы и последние сообщения. Всю переписку читает agentmeister sessions show.",
        "Claude Code sessions to continue in Codex. sessions: the sessions of a folder. read <UUID>: the last summary, plan, "
        "changed files and last messages. agentmeister sessions show reads the whole conversation."))
    parser.add_argument("section", choices=SECTIONS)
    parser.add_argument("session", nargs="?", help=tr("UUID сессии для read", "session UUID for read"))
    parser.add_argument("--project", help=tr("папка проекта для sessions", "project directory for sessions"))
    args = vars(parser.parse_args())
    if args["session"] and args["section"] != "read":
        parser.error(tr("UUID нужен только для read", "a UUID is only used with read"))
    try:
        print(json.dumps(context(args), ensure_ascii=False, indent=2))
        return 0
    except (OSError, TypeError, ValueError) as exc:
        print(exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

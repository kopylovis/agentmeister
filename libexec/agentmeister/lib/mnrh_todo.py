import glob
import hashlib
import os
import re
import time

from mnrhlib import CM, CONFIG, HOME, find_project, locked, tilde, tr, write_text

TODO_DIR = os.path.join(os.path.dirname(CONFIG), "todo")
HEAD = re.compile(r"^# (.+?) \((.+)\)$")
ITEM = re.compile(r"^- \[( |x)\] (\d{4}-\d{2}-\d{2})(?: → (\d{4}-\d{2}-\d{2}))? (.*)$")


def key_of(root):
    return "home" if root.rstrip("/") == HOME else os.path.basename(root.rstrip("/")) or "root"


def owner_of(path):
    """(имя, папка) проекта из заголовка файла, "# имя (папка)". None, если заголовок переписали от руки."""
    try:
        with open(path, encoding="utf-8", errors="surrogateescape") as f:
            m = HEAD.match(f.readline().rstrip("\n"))
    except OSError:
        return None
    return (m.group(1), m.group(2)) if m else None


def repo_of(root):
    """Репозиторий папки: у git worktree это основная папка, бэклог у них общий."""
    try:
        with open(os.path.join(root, ".git"), encoding="utf-8", errors="surrogateescape") as f:
            m = re.match(r"gitdir: (.+)/\.git/worktrees/[^/]+$", f.read().strip())
    except OSError:
        m = None
    return os.path.realpath(m.group(1) if m else root)


def path_of(root):
    """Файл называется по папке проекта. Если имя занял другой проект с такой же папкой, у этого свой файл с хвостом
    из пути. Проект, который переехал, свой файл не теряет: его прежней папки уже нет."""
    path = os.path.join(TODO_DIR, key_of(root) + ".md")
    owner = owner_of(path)
    if owner:
        folder = os.path.expanduser(owner[1])
        if os.path.isdir(folder) and repo_of(folder) != repo_of(root):
            tail = hashlib.sha256(os.fsencode(repo_of(root))).hexdigest()[:6]
            return os.path.join(TODO_DIR, f"{key_of(root)}-{tail}.md")
    return path


def read(root):
    """Строки файла как есть: задача словарем, все остальное (заголовок, заметки от руки) текстом."""
    try:
        with open(path_of(root), encoding="utf-8", errors="surrogateescape") as f:
            lines = f.read().rstrip("\n").split("\n")
    except FileNotFoundError:
        return [f"# {key_of(root)} ({tilde(root)})", ""]
    out = []
    for line in lines:
        m = ITEM.match(line)
        out.append({"done": m.group(1) == "x", "added": m.group(2), "closed": m.group(3), "text": m.group(4)} if m else line)
    return out


def load(root):
    try:
        return [row for row in read(root) if isinstance(row, dict)]
    except OSError:
        return []


def save(root, rows):
    lines = []
    # проект переехал: в заголовке новая папка, иначе по старой его файл взял бы другой проект с тем же именем
    if rows and isinstance(rows[0], str):
        m = HEAD.match(rows[0])
        if m and m.group(1) == key_of(root) and not os.path.isdir(os.path.expanduser(m.group(2))):
            rows = [f"# {key_of(root)} ({tilde(root)})"] + rows[1:]
    for it in rows:
        if isinstance(it, dict):
            closed = f" → {it['closed']}" if it.get("closed") else ""
            it = f"- [{'x' if it['done'] else ' '}] {it['added']}{closed} {it['text']}"
        lines.append(it)
    write_text(path_of(root), "\n".join(lines) + "\n")


def open_items(root):
    return [it for it in load(root) if not it["done"]]


def fmt(root, items=None, title=True):
    items = open_items(root) if items is None else items
    head = tr(f"Бэклог {key_of(root)}: ", f"Backlog {key_of(root)}: ") + (f"{len(items)}" if items else tr("пусто", "empty"))
    lines = [head] if title else []
    lines += [f"  {i}. {it['text']}  ({it['added']})" for i, it in enumerate(items, 1)]
    return "\n".join(lines)


def add(root, text):
    text = " ".join(text.split())
    if not text:
        return tr("Пустая задача, нечего добавлять.", "The task is empty, nothing to add."), True
    with locked(path_of(root)):
        rows = read(root)
        opened = [row for row in rows if isinstance(row, dict) and not row["done"]]
        if any(it["text"].lower() == text.lower() for it in opened):
            return tr(f"Уже есть в бэклоге {key_of(root)}: {text}", f"Already in the {key_of(root)} backlog: {text}"), False
        save(root, rows + [{"done": False, "added": time.strftime("%Y-%m-%d"), "closed": None, "text": text}])
    n = len(opened) + 1
    return tr(f"Добавил в бэклог {key_of(root)} (№{n}): {text}", f"Added to the {key_of(root)} backlog (#{n}): {text}"), False


def pick(root, ref):
    opened = open_items(root)
    ref = str(ref).strip()
    # задача целиком: приложение шлет текст, потому что номер на экране мог устареть, а одна задача бывает частью другой
    same = [it for it in opened if it["text"] == ref]
    if same:
        return same[0], None
    if ref.isdigit() and 1 <= int(ref) <= len(opened):
        return opened[int(ref) - 1], None
    hits = [it for it in opened if ref.lower() in it["text"].lower()] if ref else []
    if len(hits) == 1:
        return hits[0], None
    if hits:
        return None, tr(f"«{ref}» подходит к нескольким задачам, дай номер:", f"\"{ref}\" matches several tasks, give a number:") + \
            f"\n{fmt(root, hits, title=False)}"
    return None, tr(f"Нет открытой задачи «{ref}».", f"No open task \"{ref}\".") + f"\n{fmt(root)}"


def done(root, ref):
    with locked(path_of(root)):
        it, err = pick(root, ref)
        if err:
            return err, True
        rows = read(root)
        rows[rows.index(it)].update(done=True, closed=time.strftime("%Y-%m-%d"))
        save(root, rows)
    return tr("Готово: ", "Done: ") + f"{it['text']}\n{fmt(root)}", False


def remove(root, ref):
    with locked(path_of(root)):
        it, err = pick(root, ref)
        if err:
            return err, True
        save(root, [row for row in read(root) if row != it])
    return tr("Удалил: ", "Removed: ") + f"{it['text']}\n{fmt(root)}", False


def start(root, ref):
    """Начать задачу: новая сессия Claude Code в папке проекта, текст задачи первым запросом. Открывается так же, как
    open_claude: из вкладки Agentmeister вкладкой там же, из терминала вкладкой терминала. Метка todo уходит
    приложению, чтобы задача стояла там в работе, пока вкладка жива."""
    it, err = pick(root, ref)
    if err:
        return err, True
    import claude_open
    if not claude_open.trusted(root):  # ответ open_claude написан для агента: у команды нет параметра trust
        return tr(f"Claude Code еще не доверяет папке {tilde(root)}. Открой в ней сессию, ответь на его вопрос о доверии "
                  "и повтори команду.",
                  f"Claude Code doesn't trust {tilde(root)} yet. Open a session there, answer its trust question and run "
                  "the command again."), True
    text, bad = claude_open.open_claude({"path": root, "prompt": it["text"], "todo": it["text"]}, CM)
    return tr("Начинаю: ", "Starting: ") + f"{it['text']}\n{text}", bad


def everything():
    lines = []
    for f in sorted(glob.glob(os.path.join(glob.escape(TODO_DIR), "*.md"))):
        name = os.path.basename(f)[:-3]
        owner = owner_of(f)
        if owner and owner[0] != name:
            name = f"{owner[0]} ({owner[1]})"  # второй проект с таким именем: хвост файла ничего не говорит
        with open(f, encoding="utf-8") as fh:
            opened = [ITEM.match(l.rstrip("\n")) for l in fh]
        opened = [m.group(4) for m in opened if m and m.group(1) == " "]
        if opened:
            lines.append(f"{name}: {len(opened)}")
            lines += [f"  {i}. {t}" for i, t in enumerate(opened, 1)]
    return "\n".join(lines) or tr("Бэклоги пусты.", "All backlogs are empty."), False


def root_for(project, cwd=None):
    root, err = find_project(project or None, cwd)
    return root, err


LIST_TOOL = {
    "name": "todo_list",
    "description": tr("Бэклог проекта: задачи «на потом», которые живут между сессиями (в отличие от списка задач "
                      "внутри сессии). Без project — проект текущей сессии; all=true — открытые задачи всех проектов.",
                      "The project backlog: tasks for later that live across sessions (unlike the in-session task "
                      "list). Without project, the current session's project; all=true lists open tasks of all projects."),
    "annotations": {"readOnlyHint": True},
    "inputSchema": {"type": "object", "properties": {
        "project": {"type": "string", "description": tr("имя папки проекта или путь", "project folder name or path")},
        "all": {"type": "boolean", "description": tr("все проекты", "all projects")}}},
}
ADD_TOOL = {
    "name": "todo_add",
    "description": tr("Добавить задачу в бэклог проекта, когда пользователь просит записать, запомнить или отложить "
                      "что-то на потом. Одна задача — одна короткая строка, понятная без контекста этой сессии.",
                      "Add a task to the project backlog when the user asks to note, remember or postpone something. "
                      "One task is one short line that makes sense without this session's context."),
    "inputSchema": {"type": "object", "properties": {
        "text": {"type": "string"}, "project": {"type": "string"}}, "required": ["text"]},
}
DONE_TOOL = {
    "name": "todo_done",
    "description": tr("Отметить задачу бэклога сделанной (или remove=true — удалить без отметки): номер из todo_list "
                      "или кусок текста. Вызывай, когда задача из бэклога действительно сделана или пользователь просит.",
                      "Mark a backlog task done (or remove=true to delete it without marking): a number from todo_list "
                      "or part of the text. Call it when a backlog task is actually done or the user asks."),
    "inputSchema": {"type": "object", "properties": {
        "item": {"type": "string", "description": tr("номер или кусок текста", "number or part of the text")},
        "project": {"type": "string"}, "remove": {"type": "boolean"}}, "required": ["item"]},
}
TOOLS = [LIST_TOOL, ADD_TOOL, DONE_TOOL]


def handle(name, a, cwd=None):
    if name == "todo_list" and a.get("all"):
        return everything()
    root, err = root_for(a.get("project"), cwd)
    if err:
        return err, True
    if name == "todo_list":
        return fmt(root), False
    if name == "todo_add":
        return add(root, str(a.get("text") or ""))
    return (remove if a.get("remove") else done)(root, a.get("item", ""))


def usage():
    print(tr("""agentmeister todo                 бэклог этого проекта (папка git, где ты сейчас)
agentmeister todo <текст>         добавить задачу; то же: agentmeister todo add <текст>
agentmeister todo start <N|текст> начать в новой сессии Claude Code, задача станет первым запросом
agentmeister todo done <N|текст>  отметить сделанной
agentmeister todo rm <N|текст>    удалить
agentmeister todo all             открытые задачи всех проектов
agentmeister todo -p <проект> …   для другого проекта
""", """agentmeister todo                 this project's backlog (the git folder you're in)
agentmeister todo <text>          add a task; same as agentmeister todo add <text>
agentmeister todo start <N|text>  start it in a new Claude Code session, the task becomes the first prompt
agentmeister todo done <N|text>   mark done
agentmeister todo rm <N|text>     remove
agentmeister todo all             open tasks of all projects
agentmeister todo -p <project> …  for another project
"""))
    print(tr(f"Хранится в {tilde(TODO_DIR)}/<проект>.md. В Claude Code: /todo, инструменты todo_list, todo_add,\n"
             "todo_done, а при старте сессии Claude видит открытые задачи проекта.",
             f"Stored in {tilde(TODO_DIR)}/<project>.md. In Claude Code: /todo, the todo_list, todo_add and\n"
             "todo_done tools, and Claude sees the project's open tasks when a session starts."))


def cli(args):
    if args[:1] in (["-h"], ["--help"]):
        usage()
        return 0
    project = None
    if "-p" in args:
        i = args.index("-p")
        project = args[i + 1] if i + 1 < len(args) else None
        args = args[:i] + args[i + 2:]
    if args[:1] == ["all"]:
        print(everything()[0])
        return 0
    root, err = root_for(project)
    if err:
        print(f"agentmeister todo: {err}")
        return 1
    if not args or args[:1] == ["list"]:
        text, bad = fmt(root), False
    elif args[0] in ("start", "done", "rm"):
        ref = " ".join(args[1:]).strip()
        if ref:
            text, bad = {"start": start, "done": done, "rm": remove}[args[0]](root, ref)
        else:
            text, bad = fmt(root) + "\n" + tr(f"Укажи номер: agentmeister todo {args[0]} <N>",
                                              f"Give a number: agentmeister todo {args[0]} <N>"), True
    else:
        text, bad = add(root, " ".join(args[1:] if args[0] == "add" else args))
    print(text)
    return 1 if bad else 0

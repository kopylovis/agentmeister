"""Последние запуски host-run: вывод и итог, чтобы посмотреть их в окне Agentmeister и в agentmeister host-run log.

Пишет их исполнитель. Папка лежит в его папке состояния, куда сессия в песочнице писать не может, а в выводе бывают
секреты, поэтому эту папку сессия и не читает (host_run.sandbox_profile_lines). Хранится немного: конец вывода до
мегабайта, три дня, по пять последних запусков команды."""
import json
import os
import re
import secrets
import shlex
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import STATE_HOME, app_dir, paint, tilde, tr  # noqa: E402

RUNS = os.path.join(app_dir(STATE_HOME), "host-run", "runs")
KEEP_BYTES = 1 << 20  # конец вывода; файл перезаписывается, когда вырос вдвое, поэтому у идущей команды бывает до 2 МБ
KEEP_SECONDS = 3 * 86400
KEEP_PER_COMMAND = 5
KEEP_ALL = 40
SWEEP_EVERY = 3600
RUN_ID = re.compile(r"[0-9]{13}-[0-9a-f]{8}")
TAB = re.compile(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")


def new_id():
    return f"{int(time.time() * 1000):013d}-{secrets.token_hex(4)}"


class Record:
    """Один запуск. Диск заполнен или папка не пишется: команда идет дальше, просто без записи."""

    def __init__(self, name, argv, cwd, pid, tab=None, session=False):
        self.id = new_id()
        self.log = os.path.join(RUNS, self.id + ".log")
        self.fd, self.size = None, 0
        # tab и session только подпись, кто запустил: tab назвал сам клиент
        self.meta = {"id": self.id, "name": name, "cwd": cwd, "run": list(argv), "pid": pid, "runner": os.getpid(),
                     "tab": tab.lower() if isinstance(tab, str) and TAB.fullmatch(tab) else None, "session": bool(session),
                     "start": time.time(), "end": None, "code": None, "stopped": False, "cut": False, "lost": False}
        try:
            os.makedirs(RUNS, mode=0o700, exist_ok=True)
            os.chmod(RUNS, 0o700)
            self.fd = os.open(self.log, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        except OSError:
            return
        save(self.meta)

    def add(self, chunk):
        if self.fd is None:
            return
        try:
            os.write(self.fd, chunk)
            self.size += len(chunk)
            if self.size > 2 * KEEP_BYTES:
                self.trim()
        except OSError:
            self.close()

    def trim(self):
        with open(self.log, "rb") as f:
            f.seek(-KEEP_BYTES, os.SEEK_END)
            tail = f.read()
        # с начала строки, если она недалеко: иначе первой стояла бы половина строки
        line = tail.find(b"\n", 0, 65536)
        tail = tail[line + 1:] if line >= 0 else tail
        tmp = self.log + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        try:
            os.write(fd, tail)
            os.replace(tmp, self.log)
        except OSError:
            os.close(fd)
            raise
        os.close(self.fd)
        self.fd, self.size = fd, len(tail)
        if not self.meta["cut"]:
            self.meta["cut"] = True
            save(self.meta)

    def end(self, code, stopped=False):
        if self.fd is not None and self.size > KEEP_BYTES:
            try:
                self.trim()
            except OSError:
                pass
        self.close()
        self.meta.update(end=time.time(), code=code, stopped=bool(stopped))
        if os.path.exists(self.log):
            save(self.meta)

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def save(meta):
    path = os.path.join(RUNS, meta["id"] + ".json")
    try:
        fd = os.open(path + ".tmp", os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", errors="replace") as f:
            json.dump(meta, f, ensure_ascii=False)
        os.replace(path + ".tmp", path)
    except OSError:
        pass


def alive(pid):
    try:
        os.kill(pid, 0)
    except (ProcessLookupError, OverflowError, ValueError, TypeError):
        return False
    except PermissionError:
        pass
    return True


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def read():
    """Запуски, новые первыми. Нет папки: пустой список. Папка закрыта песочницей: PermissionError."""
    try:
        names = os.listdir(RUNS)
    except FileNotFoundError:
        return []
    out = []
    for file in names:
        if not file.endswith(".json") or not RUN_ID.fullmatch(file[:-5]):
            continue
        try:
            with open(os.path.join(RUNS, file), encoding="utf-8") as f:
                meta = json.load(f)
        except (OSError, ValueError):
            continue
        if not isinstance(meta, dict) or not isinstance(meta.get("name"), str) or number(meta.get("start")) is None:
            continue
        meta["id"] = file[:-5]
        meta["end"] = number(meta.get("end"))
        # исполнителя больше нет, а итога он не записал: команда уже не его, чем она кончилась, не узнать
        if meta["end"] is None and not alive(meta.get("runner")):
            meta["lost"] = True
        out.append(meta)
    return sorted(out, key=lambda m: m["id"], reverse=True)


def running(meta):
    return meta["end"] is None and not meta.get("lost")


def remove(run_id):
    for end in (".json", ".log", ".json.tmp", ".log.tmp"):
        try:
            os.remove(os.path.join(RUNS, run_id + end))
        except OSError:
            pass


def sweep(now=None):
    """Убрать старое и лишнее. Идущие запуски не трогаем."""
    now = now or time.time()
    try:
        runs = read()
        left = {name.split(".")[0] for name in os.listdir(RUNS)}
    except OSError:
        return
    counts, total = {}, 0
    for meta in runs:
        left.discard(meta["id"])
        if running(meta):
            continue
        counts[meta["name"]] = counts.get(meta["name"], 0) + 1
        total += 1
        if now - (meta["end"] or meta["start"]) > KEEP_SECONDS or counts[meta["name"]] > KEEP_PER_COMMAND or total > KEEP_ALL:
            remove(meta["id"])
    # вывод без записи о запуске: запись не прочиталась или ее не успели сделать
    for run_id in left:
        if RUN_ID.fullmatch(run_id) and now - int(run_id[:13]) / 1000 > 3600:
            remove(run_id)


def adopt():
    """Старт исполнителя: он на Mac один, и чужие незаконченные запуски уже никто не допишет."""
    try:
        runs = read()
    except OSError:
        return
    for meta in runs:
        if meta["end"] is None:
            meta.update(lost=True, end=time.time())
            save(meta)


def keep_sweeping():
    while True:
        sweep()
        time.sleep(SWEEP_EVERY)


def clock(seconds):
    s = max(int(seconds), 0)
    return tr(f"{s} с", f"{s} s") if s < 60 else f"{s // 60}:{s % 60:02d}" if s < 3600 else \
        f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}"


def outcome(meta, now=None):
    if running(meta):
        return tr("идет ", "running for ") + clock((now or time.time()) - meta["start"])
    if meta.get("lost"):
        return tr("прервана вместе с исполнителем", "cut off with the runner")
    took = clock(meta["end"] - meta["start"])
    if meta.get("stopped"):
        return tr(f"остановлена через {took}", f"stopped after {took}")
    return tr(f"прошла за {took}", f"passed in {took}") if meta.get("code") == 0 else \
        tr(f"не прошла, код {meta.get('code')}, {took}", f"failed, exit code {meta.get('code')}, {took}")


def when(meta):
    at = time.localtime(meta["start"])
    return time.strftime("%H:%M" if at[:3] == time.localtime()[:3] else "%d.%m %H:%M", at)


def command_log(argv):
    """agentmeister host-run log [имя]: список запусков или вывод последнего запуска команды."""
    try:
        sweep()
        runs = read()
    except PermissionError:
        print(tr("agentmeister host-run: сессия через proxy не видит вывод прошлых запусков, в нем бывают секреты. "
                 "Его показывают окно Agentmeister и эта же команда в обычном терминале",
                 "agentmeister host-run: a proxied session can't see the output of past runs, it may hold secrets. "
                 "The Agentmeister window shows it, and so does this command in a regular terminal"), file=sys.stderr)
        return 1
    if not argv:
        if not runs:
            print(tr("За последние три дня запусков не было.", "No runs in the last three days."))
            return 0
        width = max(len(m["name"]) for m in runs)
        for meta in runs:
            tail = tr("  из сессии", "  from a session") if meta.get("session") else ""
            print(f"  {when(meta):>11}  {meta['name']:<{width}}  {outcome(meta)}" + paint(tail, "2"))
        print(tr("Вывод последнего запуска: agentmeister host-run log <имя>",
                 "Output of the last run: agentmeister host-run log <name>"))
        return 0
    meta = next((m for m in runs if argv[0] in (m["name"], m["id"])), None)
    if not meta:
        print(tr(f"agentmeister host-run: у {argv[0]} нет запусков за последние три дня",
                 f"agentmeister host-run: {argv[0]} has no runs in the last three days"), file=sys.stderr)
        return 1
    run = meta.get("run") if isinstance(meta.get("run"), list) else []
    # заголовок в stderr: вывод можно отдать в grep или в файл
    print(paint(f"{when(meta)}  {outcome(meta)}  {shlex.join(map(str, run))}" + tr(" в ", " in ") + tilde(str(meta.get("cwd"))), "2"),
          file=sys.stderr)
    if meta.get("cut"):
        print(paint(tr("Начало не хранится, только последний мегабайт.", "The beginning isn't kept, only the last megabyte."), "2"),
              file=sys.stderr)
    try:
        with open(os.path.join(RUNS, meta["id"] + ".log"), "rb") as f:
            sys.stdout.flush()
            sys.stdout.buffer.write(f.read())
            sys.stdout.buffer.flush()
    except OSError as e:
        print(f"agentmeister host-run: {e}", file=sys.stderr)
        return 1
    return 0

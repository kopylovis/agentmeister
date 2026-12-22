"""Задания перезапуска для хука zsh: ~/.cache/agentmeister/restart/<tty>, по одному на вкладку.

/restart, /forget, /fresh, /slim и перезапуск Codex кладут сюда JSON с данными: id сессии, папку, режим,
флаги. Сессия через proxy (agentmeister -x) пишет сюда из песочницы, поэтому файл не выполняется как команда
shell. Хук share/agentmeister/restart.zsh вызывает этот модуль: take читает и удаляет задание, проверяет
поля (только известные флаги, папка существует, id сессии похож на UUID) и печатает папку и строку для истории,
run строит argv сам и запускает. Модуль берет только stdlib, mnrhlib и claude_proc: хук ждет его перед
приглашением.

Задание из песочницы не должно выпустить сессию из нее. Поэтому take верит заданию целиком, только если рядом
лежит расписка в папке состояния proxy (VOUCHES), куда песочница писать не может: ее кладет write, когда пишет
не из песочницы (обычная сессия без proxy). Без расписки задание сверяется с записью лаунчера этой вкладки
(TABS, ее пишет proxy run до песочницы): proxy и строгость не снимаются, а флаги, ослабляющие защиту
(--dangerously-skip-permissions, --settings, --mcp-config и другие не из SAFE_FLAGS), остаются, только если
с ними и запускалась последняя proxy-сессия этой вкладки.
"""
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mnrhlib import CM, LOCAL_CLI, RESTART_QUEUE, STATE_HOME, UUID_RE, app_dir, tr  # noqa: E402
from claude_proc import CLAUDE_BIN, DROP, FLAG_VALUES  # noqa: E402

# в папке состояния proxy (proxy.STATE): песочница сессии ее не меняет
PROXY_STATE = os.path.join(app_dir(STATE_HOME), "proxy")
# записи лаунчера proxy run по имени tty: с какой подпиской, строгостью и флагами шла последняя proxy-сессия вкладки
TABS = os.path.join(PROXY_STATE, "tabs")
# расписки за задания, написанные не из песочницы: sha256 задания по имени tty
VOUCHES = os.path.join(PROXY_STATE, "restart-ok")

FORMAT = 2
# MNRH_RESTART_HOOK из restart.zsh: хук, который понимает эти задания. Хук версии 1 выполнял файл через eval.
HOOK_VERSION = "2"
MAX_AGE = 120
MAX_SIZE = 256 * 1024
MODES = ("restart", "forget", "fresh", "slim")
CLAUDE_KEYS = {"v", "kind", "cwd", "mode", "session", "new_session", "update", "proxy", "caffeinate", "flags", "strict"}
CODEX_KEYS = {"v", "kind", "cwd", "session", "update", "proxy"}
CAFFEINATE_FLAG = re.compile(r"^-[dimsu]+$")
# имя подписки proxy, как SUB_NAME в proxy.py: задание пишет сессия из песочницы, лишнего не пропускаем
SUB_NAME = re.compile(r"[a-z][a-z0-9-]{0,19}")
# Флаги сессии задает само задание (--resume, --session-id), а имя (-n, --name) оставляем
SESSION_FLAGS = DROP - {"-n", "--name"}
# флаги, которые защиту не ослабляют: их задание переносит и без расписки. Остальные (права, настройки и хуки,
# MCP, плагины, папки, системный промпт, инструменты) только с распиской или как у последней proxy-сессии вкладки
SAFE_FLAGS = {"--model", "--effort", "--fallback-model", "-n", "--name", "--autocompact", "--max-budget-usd",
              "-d", "--debug", "--verbose", "--brief", "--ax-screen-reader", "--no-chrome", "--prompt-suggestions",
              "--disallowedTools", "--disallowed-tools", "--strict-mcp-config", "--safe-mode", "--restricted",
              "--disable-slash-commands", "--exclude-dynamic-system-prompt-sections", "--forward-subagent-text",
              "--include-hook-events", "--include-partial-messages"}


class JobError(ValueError):
    pass


def queue_path(tty):
    return os.path.join(RESTART_QUEUE, os.path.basename(tty))


def known_flag(name):
    return name in FLAG_VALUES and name not in SESSION_FLAGS


def clean_flags(flags):
    """Для записи: убрать флаги, которых нет в списке, вместе с их значениями. (оставленные, убранные)."""
    kept, dropped, i = [], [], 0
    while i < len(flags):
        a = flags[i]
        i += 1
        name, eq, _ = a.partition("=")
        if a.startswith("-") and known_flag(name):
            kind = "none" if eq else FLAG_VALUES[name]
            if eq and FLAG_VALUES[name] == "none":
                dropped.append(a)
                continue
            take = 1 if kind == "one" else 0
            if kind in ("maybe", "many"):
                while i + take < len(flags) and not flags[i + take].startswith("-"):
                    take += 1
                    if kind == "maybe":
                        break
            if i + take > len(flags):
                dropped.append(a)
                continue
            kept += [a] + flags[i:i + take]
            i += take
            continue
        dropped.append(a)
        while i < len(flags) and not flags[i].startswith("-"):
            dropped.append(flags[i])
            i += 1
    return kept, dropped


def check_flags(flags):
    if not isinstance(flags, list) or not all(isinstance(a, str) and "\0" not in a for a in flags):
        raise JobError(tr("flags должен быть списком строк", "flags must be a list of strings"))
    kept, dropped = clean_flags(flags)
    if dropped or kept != flags:
        raise JobError(tr(f"незнакомые флаги claude: {' '.join(dropped) or ' '.join(flags)}",
                          f"unknown claude flags: {' '.join(dropped) or ' '.join(flags)}"))
    return flags


def check_caffeinate(flags):
    if flags is None:
        return None
    if not isinstance(flags, list) or not all(isinstance(a, str) for a in flags):
        raise JobError(tr("caffeinate должен быть списком строк", "caffeinate must be a list of strings"))
    i = 0
    while i < len(flags):
        if flags[i] in ("-t", "-w"):
            if i + 1 >= len(flags) or not flags[i + 1].isdigit():
                raise JobError(tr(f"caffeinate {flags[i]} без числа", f"caffeinate {flags[i]} without a number"))
            i += 2
        elif CAFFEINATE_FLAG.match(flags[i]):
            i += 1
        else:
            raise JobError(tr(f"незнакомый флаг caffeinate: {flags[i]}", f"unknown caffeinate flag: {flags[i]}"))
    return flags


def check_session(value, field):
    if not isinstance(value, str) or not UUID_RE.fullmatch(value):
        raise JobError(tr(f"{field} не похож на id сессии", f"{field} doesn't look like a session id"))
    return value


def validate(job):
    """Проверить задание и вернуть его в нормальном виде. Ошибка — JobError."""
    if not isinstance(job, dict) or job.get("v") != FORMAT:
        raise JobError(tr("не задание agentmeister этой версии", "not a job for this agentmeister version"))
    kind = job.get("kind")
    keys = CLAUDE_KEYS if kind == "claude" else CODEX_KEYS if kind == "codex" else None
    if keys is None:
        raise JobError(tr(f"неизвестный вид задания {kind!r}", f"unknown job kind {kind!r}"))
    extra = set(job) - keys
    if extra:
        raise JobError(tr(f"лишние поля: {', '.join(sorted(extra))}", f"extra fields: {', '.join(sorted(extra))}"))
    cwd = job.get("cwd")
    if not isinstance(cwd, str) or not os.path.isabs(cwd) or "\0" in cwd:
        raise JobError(tr("cwd должен быть полным путем", "cwd must be an absolute path"))
    if not os.path.isdir(cwd):
        raise JobError(tr(f"папки {cwd} нет", f"folder {cwd} doesn't exist"))
    if not isinstance(job.get("update", False), bool):
        raise JobError(tr("update должен быть true или false", "update must be true or false"))
    proxy = job.get("proxy", False)
    # proxy: true (каскад по подпискам) или имя подписки, через которую шла сессия
    if not isinstance(proxy, bool) and not (isinstance(proxy, str) and SUB_NAME.fullmatch(proxy)):
        raise JobError(tr("proxy должен быть true, false или именем подписки",
                          "proxy must be true, false or a subscription name"))
    out = {"v": FORMAT, "kind": kind, "cwd": cwd, "session": check_session(job.get("session"), "session"),
           "update": job.get("update", False), "proxy": job.get("proxy", False)}
    if kind == "codex":
        return out
    mode = job.get("mode")
    if mode not in MODES:
        raise JobError(tr(f"неизвестный режим {mode!r}", f"unknown mode {mode!r}"))
    new = mode in ("forget", "fresh")
    # strict: строгий режим proxy (-x --strict), имеет смысл только вместе с proxy
    strict = job.get("strict", False)
    if not isinstance(strict, bool):
        raise JobError(tr("strict должен быть true или false", "strict must be true or false"))
    out["strict"] = strict and out["proxy"] is not False
    out.update(mode=mode, new_session=check_session(job.get("new_session", out["session"]), "new_session"),
               caffeinate=check_caffeinate(job.get("caffeinate")), flags=check_flags(job.get("flags", [])))
    if new == (out["new_session"] == out["session"]):
        raise JobError(tr("new_session нужен для forget и fresh и только для них",
                          "new_session is needed for forget and fresh, and only for them"))
    if out["update"] and mode != "restart":
        raise JobError(tr("update бывает только у restart", "update is only allowed for restart"))
    return out


def claude_job(cwd, mode, session, new_session=None, update=False, proxy=False, caffeinate=None, flags=(), strict=False):
    return validate({"v": FORMAT, "kind": "claude", "cwd": cwd, "mode": mode, "session": session,
                     "new_session": new_session or session, "update": update, "proxy": proxy,
                     "caffeinate": caffeinate, "flags": list(flags), "strict": strict})


def codex_job(cwd, session, update=False, proxy=False):
    return validate({"v": FORMAT, "kind": "codex", "cwd": cwd, "session": session, "update": update,
                     "proxy": proxy})


def flag_groups(flags):
    """Флаги по одному с их значениями: [("--model", "opus"), ("--verbose",)]. Незнакомые пропускаются."""
    kept, _ = clean_flags(list(flags))
    out, i = [], 0
    while i < len(kept):
        j = i + 1
        while j < len(kept) and not (kept[j].startswith("-") and known_flag(kept[j].partition("=")[0])):
            j += 1
        out.append(tuple(kept[i:j]))
        i = j
    return out


def digest(job):
    return hashlib.sha256(json.dumps(job, ensure_ascii=False, sort_keys=True).encode()).hexdigest()


def write_private(path, data):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, sort_keys=True)
            f.write("\n")
        os.replace(tmp, path)
    except BaseException:
        try:
            os.remove(tmp)
        except OSError:
            pass
        raise


def read_private(path):
    """JSON из папки состояния proxy: обычный файл этого пользователя или None."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size > MAX_SIZE:
            return None
        data = json.loads(os.read(fd, MAX_SIZE + 1).decode("utf-8", "replace"))
    except (OSError, ValueError):
        return None
    finally:
        os.close(fd)
    return data if isinstance(data, dict) else None


def vouch(tty, job):
    """Расписка за задание вкладки tty. Из песочницы proxy папка закрыта, и тогда расписки нет: False."""
    try:
        write_private(os.path.join(VOUCHES, os.path.basename(tty)), {"sha": digest(job), "time": time.time()})
        return True
    except OSError:
        return False


def note_launch(tty, proxy, strict, argv, kind="claude"):
    """Запись лаунчера proxy run (до песочницы): с чем идет proxy-сессия во вкладке tty."""
    flags = []
    bins = {"claude", os.path.basename(CLAUDE_BIN)}
    at = next((i for i, a in enumerate(argv) if os.path.basename(a) in bins), None)
    if kind == "claude" and at is not None:
        flags = [a for g in flag_groups(argv[at + 1:]) for a in g]
    try:
        write_private(os.path.join(TABS, os.path.basename(tty)),
                      {"proxy": proxy or True, "strict": bool(strict), "kind": kind, "flags": flags,
                       "time": time.time()})
    except OSError:
        pass


def launch_record(tty):
    data = read_private(os.path.join(TABS, os.path.basename(tty)))
    if not data:
        return None
    proxy = data.get("proxy")
    if not (proxy is True or (isinstance(proxy, str) and SUB_NAME.fullmatch(proxy))):
        proxy = True
    flags = data.get("flags")
    return {"proxy": proxy, "strict": data.get("strict") is True,
            "flags": [a for a in flags if isinstance(a, str)] if isinstance(flags, list) else []}


def vouched(tty, job):
    path = os.path.join(VOUCHES, os.path.basename(tty))
    data = read_private(path)
    if data is None:
        return False
    try:
        os.unlink(path)
    except OSError:
        pass
    when = data.get("time")
    return (data.get("sha") == digest(job) and isinstance(when, (int, float))
            and -5 < time.time() - when <= MAX_AGE)


def confine(tty, job):
    """Задание без расписки (его могла написать сессия из песочницы): не снимать proxy и строгость последней
    proxy-сессии вкладки и не добавлять флаги, которые ослабляют защиту. -> (задание, что поменяно)."""
    if vouched(tty, job):
        return job, []
    job, notes = dict(job), []
    record = launch_record(tty)
    if record:
        if job["proxy"] is False:
            job["proxy"] = record["proxy"]
            notes.append(tr("сессия этой вкладки шла через proxy, перезапуск тоже через него",
                            "this tab's session went through the proxy, so the restart does too"))
        if job["kind"] == "claude" and record["strict"] and not job.get("strict"):
            job["strict"] = True
            notes.append(tr("строгий режим сохранен", "strict mode is kept"))
    if job["kind"] == "claude":
        allowed = set(flag_groups(record["flags"])) if record else set()
        kept, dropped = [], []
        for g in flag_groups(job["flags"]):
            (kept if g[0].partition("=")[0] in SAFE_FLAGS or g in allowed else dropped).extend(g)
        if dropped:
            job["flags"] = kept
            notes.append(tr(f"флаги не перенесены, с ними сессия не запускалась: {shlex.join(dropped)}",
                            f"flags not carried over, the session wasn't started with them: {shlex.join(dropped)}"))
    return validate(job), notes


def steps(job):
    """Что выполнить по порядку: список (argv, тихо), последний шаг заменяет процесс."""
    via = ["--via", job["proxy"]] if isinstance(job["proxy"], str) else []
    if job["kind"] == "codex":
        program = LOCAL_CLI if job["proxy"] else shutil.which("agentmeister") or LOCAL_CLI
        return [([program, "--harness", "codex", "restart", job["session"]]
                 + (["--update"] if job["update"] else []) + ((via or ["--proxy"]) if job["proxy"] else []), False)]
    # строгость сессии передается явно: перезапуск той же сессии не должен менять ее из-за proxy strict в настройках
    strict = ["--strict"] if job.get("strict") else ["--no-strict"]
    proxy = [LOCAL_CLI, "proxy", "run", "--claude", *via, *strict, "--"] if job["proxy"] else []
    new = job["mode"] in ("forget", "fresh")
    out = []
    if job["caffeinate"] is not None:
        # после agentmeister lid setup сторож держит Mac и с закрытой крышкой; без правила keep ничего не делает
        out.append(([CM, "lid", "keep"], True))
    if job["update"]:
        # claude update у установки из Homebrew ничего не ставит, agent-update выбирает brew upgrade или claude update
        import proxy as proxy_lib
        out.append((proxy_lib.update_prefix(bool(job["proxy"]), via[-1] if via else None)
                    + [LOCAL_CLI, "agent-update", "claude"], False))
    if new:
        out.append((["clear"], False))
    if job["mode"] == "slim":
        out.append(([CM, "sessions", "slim", job["session"], "-y", "--notice"], False))
    run = (proxy + (["caffeinate"] + job["caffeinate"] if job["caffeinate"] is not None else []) + [CLAUDE_BIN]
           + (["--session-id", job["new_session"]] if new else ["--resume", job["session"]]) + job["flags"])
    out.append((run, False))
    return out


def shell_line(job):
    """То же задание строкой shell: для истории zsh, лога и AppleScript в Terminal и iTerm2."""
    parts = []
    for argv, quiet in steps(job):
        if argv == ["clear"]:
            parts.append("clear; printf '\\033[3J'")
        else:
            parts.append(shlex.join(argv) + (" >/dev/null 2>&1" if quiet else ""))
    return f"cd {shlex.quote(job['cwd'])} && {{ " + "; ".join(parts) + "; }"


def write(path, job):
    """Положить задание атомарно, права 0600, и расписку за него, если пишем не из песочницы."""
    job = validate(job)
    write_private(path, job)
    vouch(path, job)
    return job


def legacy_hint(text):
    """Задание старой версии было строкой shell. Выполнять его нельзя, но можно подсказать команду."""
    m = re.search(r"--resume[= ]'?([0-9a-f-]{36})", text) or re.search(r"--session-id[= ]'?([0-9a-f-]{36})", text)
    if m and UUID_RE.fullmatch(m.group(1)):
        return f"{CLAUDE_BIN} --resume {m.group(1)}"
    m = re.search(r"--harness codex restart '?([0-9a-f-]{36})", text)
    if m and UUID_RE.fullmatch(m.group(1)):
        return f"agentmeister --harness codex restart {m.group(1)}"
    return None


def read(path):
    """Прочитать и удалить задание. None: его нет или оно старше двух минут. Плохое — JobError."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    except OSError as e:
        try:
            os.unlink(path)
        except OSError:
            pass
        raise JobError(tr(f"не открыл задание: {e.strerror or e}", f"couldn't open the job: {e.strerror or e}"))
    try:
        info = os.fstat(fd)
        os.unlink(path)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise JobError(tr("задание не обычный файл этого пользователя",
                              "the job isn't a regular file owned by this user"))
        if time.time() - info.st_mtime > MAX_AGE:
            return None
        if info.st_size > MAX_SIZE:
            raise JobError(tr("задание слишком большое", "the job is too large"))
        raw = os.read(fd, MAX_SIZE + 1)
    finally:
        os.close(fd)
    text = raw.decode("utf-8", "replace")
    try:
        job = json.loads(text)
    except ValueError:
        hint = legacy_hint(text)
        raise JobError(tr("задание в старом формате (строка shell), такие больше не выполняются",
                          "the job is in the old format (a shell line), these no longer run")
                       + (tr(f". Открыть сессию: {hint}", f". To open the session: {hint}") if hint else ""))
    return validate(job)


def take(path, out=None, err=None):
    """Для хука: прочитать задание, напечатать папку и строку для истории через NUL. 1: выполнять нечего."""
    out = out or sys.stdout
    err = err or sys.stderr
    try:
        job = read(path)
        if job is not None:
            job, notes = confine(path, job)
            for note in notes:
                print(f"agentmeister: {note}", file=err)
    except JobError as e:
        print(tr(f"agentmeister: перезапуск пропущен: {e}", f"agentmeister: restart skipped: {e}"), file=err)
        return 1
    if job is None:
        return 1
    out.write("\0".join([job["cwd"], shell_line(job), json.dumps(job, ensure_ascii=False)]))
    out.flush()
    return 0


def run(text):
    """Выполнить проверенное задание из take: шаги по очереди, последний заменяет процесс."""
    try:
        job = validate(json.loads(text))
    except (ValueError, JobError) as e:
        print(tr(f"agentmeister: перезапуск пропущен: {e}", f"agentmeister: restart skipped: {e}"), file=sys.stderr)
        return 1
    os.chdir(job["cwd"])
    todo = steps(job)
    try:
        for argv, quiet in todo[:-1]:
            quiet_io = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL} if quiet else {}
            try:
                subprocess.run(argv, **quiet_io)
            except OSError as e:
                if not quiet:
                    print(tr(f"agentmeister: не запустил {argv[0]}: {e}", f"agentmeister: couldn't start {argv[0]}: {e}"),
                          file=sys.stderr)
            if argv == ["clear"]:
                sys.stdout.write("\033[3J")
                sys.stdout.flush()
    except KeyboardInterrupt:
        return 130
    argv = todo[-1][0]
    # Python игнорирует SIGPIPE и SIGXFSZ, а exec это наследует
    for sig in (signal.SIGPIPE, signal.SIGXFSZ):
        signal.signal(sig, signal.SIG_DFL)
    try:
        os.execvp(argv[0], argv)
    except OSError as e:
        print(tr(f"agentmeister: не запустил {argv[0]}: {e}", f"agentmeister: couldn't start {argv[0]}: {e}"),
              file=sys.stderr)
        return 127


def main(args):
    if len(args) == 2 and args[0] == "take":
        return take(args[1])
    if len(args) == 2 and args[0] == "run":
        return run(args[1])
    print(tr("restart_job.py take <файл> | run <json>: вызывает хук share/agentmeister/restart.zsh",
             "restart_job.py take <file> | run <json>: called by the share/agentmeister/restart.zsh hook"),
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

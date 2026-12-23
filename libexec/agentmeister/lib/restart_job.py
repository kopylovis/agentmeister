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
(TABS, ее пишет proxy run до песочницы) по правилу launch_policy: proxy и строгость не снимаются, без записи
перезапуск идет через proxy и строго, а флаги, ослабляющие защиту (--dangerously-skip-permissions, --settings,
--mcp-config и другие), остаются, только если с ними и запускалась последняя proxy-сессия этой вкладки.

Имя файла задания выбирает тот, кто пишет, поэтому сессия могла бы положить его и для чужой вкладки. Чтобы это было
видно, лаунчер на каждый запуск заводит в той же закрытой папке свою (LAUNCHES/<id>), и песочница пускает писать в нее
только сессию этого запуска. Туда сессия кладет подпись под заданием (sign). Id сессии для этого не годится: он
меняется после /clear, а реестр ~/.claude/sessions, где его можно узнать, открыт на запись всем сессиям. Задание без
подписи считается чужим: строго и без своих флагов. Так же подписаны записи для agentmeister restore (claude_live), а
запись самого запуска лежит рядом с папкой, в LAUNCHES/<id>.json, и сессии закрыта. Если сам хук идет в песочнице
(вкладка терминала через proxy), строгость не поднимается: из песочницы сессия и так не выйдет, а включить строгий
режим изнутри нельзя.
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
from mnrhlib import CM, CONFIG_HOME, LOCAL_CLI, RESTART_QUEUE, STATE_HOME, UUID_RE, app_dir, tr  # noqa: E402
from claude_proc import CLAUDE_BIN  # noqa: E402
from launch_policy import SUB_NAME, Refused, decide, split_flags  # noqa: E402

# настройка mihomo (proxy.CONFIG): есть она, значит, перезапуск через proxy возможен
PROXY_CONFIG = os.path.join(app_dir(CONFIG_HOME), "proxy", "config.yaml")

# в папке состояния proxy (proxy.STATE): песочница сессии ее не меняет
PROXY_STATE = os.path.join(app_dir(STATE_HOME), "proxy")
# записи лаунчера proxy run по имени tty: с какой подпиской, строгостью и флагами шла последняя proxy-сессия вкладки
TABS = os.path.join(PROXY_STATE, "tabs")
# расписки за задания, написанные не из песочницы: sha256 задания по имени tty
VOUCHES = os.path.join(PROXY_STATE, "restart-ok")
# папки запусков proxy run: в свою сессия пишет и из песочницы, в чужие нет. Какая своя, лаунчер говорит в переменной
LAUNCHES = os.path.join(PROXY_STATE, "launches")
LAUNCH_VAR = "AGENTMEISTER_LAUNCH"
LAUNCH_ID = re.compile(r"(\d{1,7})-[0-9a-f]{16}")
LAUNCH_DAYS = 31  # дольше, чем agentmeister restore помнит сессии (claude_live.KEEP_DAYS)

FORMAT = 2
# MNRH_RESTART_HOOK из restart.zsh: хук, который понимает эти задания. Хук версии 1 выполнял файл через eval.
HOOK_VERSION = "2"
MAX_AGE = 120
MAX_SIZE = 256 * 1024
MODES = ("restart", "forget", "fresh", "slim")
CLAUDE_KEYS = {"v", "kind", "cwd", "mode", "session", "new_session", "update", "proxy", "caffeinate", "flags", "strict"}
CODEX_KEYS = {"v", "kind", "cwd", "session", "update", "proxy"}
CAFFEINATE_FLAG = re.compile(r"^-[dimsu]+$")


class JobError(ValueError):
    pass


def queue_path(tty):
    return os.path.join(RESTART_QUEUE, os.path.basename(tty))


def clean_flags(flags):
    """Для записи: убрать флаги, которых нет в списке, вместе с их значениями. (оставленные, убранные)."""
    groups, dropped = split_flags(flags)
    return [a for g in groups for a in g], dropped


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
    return split_flags(list(flags))[0]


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
    """Расписка за задание вкладки tty. Из песочницы proxy папка закрыта, и тогда расписки нет: False. Вместо нее
    сессия подписывает задание в папке своего запуска."""
    name = os.path.basename(tty)
    try:
        write_private(os.path.join(VOUCHES, name), {"sha": digest(job), "time": time.time()})
        return True
    except OSError:
        sign(name, job)
        return False


def new_launch():
    """Завести папку запуска, до песочницы. -> id или None: тогда запись вкладки останется без него, как у прежней
    версии, и подписи по ней не спросят."""
    launch = f"{os.getpid()}-{os.urandom(8).hex()}"
    try:
        os.makedirs(os.path.join(LAUNCHES, launch), mode=0o700)
        names = os.listdir(LAUNCHES)
    except OSError:
        return None
    for name in names:
        known = LAUNCH_ID.fullmatch(name)  # запись <id>.json уходит вместе с папкой
        path = os.path.join(LAUNCHES, name)
        try:
            if not known or time.time() - os.lstat(path).st_mtime < LAUNCH_DAYS * 86400 or \
                    os.path.exists(os.path.join(PROXY_STATE, "holders", known.group(1))):
                continue
            shutil.rmtree(path, ignore_errors=True)
            os.unlink(path + ".json")
        except OSError:
            continue
    return launch


def signature(launch, name):
    """Где лежит подпись сессии запуска launch под просьбой name. None, если это не id запуска."""
    if not isinstance(launch, str) or not LAUNCH_ID.fullmatch(launch):
        return None
    return os.path.join(LAUNCHES, launch, os.path.basename(name))


def sign(name, data):
    """Подпись сессии под просьбой data в папке ее запуска: ее прочтет signed. False: папки нет или она не своя."""
    path = signature(os.environ.get(LAUNCH_VAR), name)
    if not path:
        return False
    try:
        write_private(path, {"sha": digest(data), "time": time.time()})
        return True
    except OSError:
        return False


def signed(launch, name, data):
    """Просьбу data подписала сессия запуска launch."""
    path = signature(launch, name)
    note = read_private(path) if path else None
    return bool(note) and note.get("sha") == digest(data)


def inside():
    """Идет ли сам этот процесс в песочнице proxy: у вкладки терминала через proxy в ней и zsh с хуком. Переменная
    могла просочиться в обычный терминал, поэтому решает ядро."""
    if not os.environ.get("MNRH_PROXY"):
        return False
    import host_run
    return host_run.sandboxed(os.getpid())


def note_launch(tty, proxy, strict, argv, kind="claude", launch=None):
    """Запись лаунчера proxy run (до песочницы): с чем идет proxy-сессия во вкладке tty. launch: new_launch()."""
    flags = []
    bins = {"claude", os.path.basename(CLAUDE_BIN)}
    at = next((i for i, a in enumerate(argv) if os.path.basename(a) in bins), None)
    if kind == "claude" and at is not None:
        flags = [a for g in flag_groups(argv[at + 1:]) for a in g]
    record = {"proxy": proxy or True, "strict": bool(strict), "kind": kind, "flags": flags, "time": time.time()}
    paths = [os.path.join(TABS, os.path.basename(tty))]
    if launch:
        record["launch"] = launch
        paths.append(os.path.join(LAUNCHES, launch + ".json"))
    for path in paths:
        try:
            write_private(path, record)
        except OSError:
            pass


def launch_record(tty=None, launch=None):
    """Запись лаунчера о последней proxy-сессии вкладки tty или о запуске launch, даже если вкладка уже другая."""
    if launch is not None and not signature(launch, "x"):
        return None
    data = read_private(os.path.join(LAUNCHES, launch + ".json") if launch else os.path.join(TABS, os.path.basename(tty)))
    if not data:
        return None
    launch, when = data.get("launch"), data.get("time")
    if launch is None and not (isinstance(when, (int, float)) and time.time() - when < LAUNCH_DAYS * 86400):
        return None  # от прежней версии, без папки запуска: чужую просьбу по такой записи не отличить, и она не вечная
    proxy = data.get("proxy")
    if not (proxy is True or (isinstance(proxy, str) and SUB_NAME.fullmatch(proxy))):
        proxy = True
    flags = data.get("flags")
    if launch is not None and not (isinstance(launch, str) and LAUNCH_ID.fullmatch(launch)):
        return None
    return {"proxy": proxy, "strict": data.get("strict") is True, "launch": launch, "kind": data.get("kind", "claude"),
            "flags": [a for a in flags if isinstance(a, str)] if isinstance(flags, list) else []}


def vouched(tty, job, folder=None):
    """Есть ли свежая расписка за задание в папке folder (по умолчанию VOUCHES). Она на один раз."""
    path = os.path.join(folder or VOUCHES, os.path.basename(tty))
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
    tab, within = launch_record(tty), inside()
    if tab and within and tab["launch"] != os.environ.get(LAUNCH_VAR):
        tab = None  # терминал tmux или другой программы внутри вкладки: запись осталась от чужого запуска
    if tab and tab["launch"] and not vouched(tty, job, os.path.join(LAUNCHES, tab["launch"])):
        tab = dict(tab, foreign=True)
    try:
        plan = decide(job, tab, proxy_ready=os.path.isfile(PROXY_CONFIG), inside=within)
    except Refused as e:
        raise JobError(str(e))
    job = dict(job, proxy=plan.proxy)
    if job["kind"] == "claude":
        job.update(strict=plan.strict, flags=plan.flags)
    return validate(job), plan.notes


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

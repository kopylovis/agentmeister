"""agentmeister pr: открытые pull request проекта на GitHub и что с их проверками CI.

Для человека это список. Приложение спрашивает то же в JSON: по одной ветке для чипа в заголовке вкладки (--branch),
по всему проекту для экрана проекта. Один вопрос это один запрос gh, у него есть предел времени.

Адрес репозитория читается из .git/config, который мог записать агент из песочницы, а названия PR, веток и проверок и
журнал CI пишет кто угодно на GitHub. Поэтому gh запускается не в папке проекта (он звал бы там git), чужому хосту
запрос не уходит, а из текста вычищаются управляющие символы.
"""
import calendar
import hashlib
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
import unicodedata

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import claude_parallel  # noqa: E402
from mnrhlib import (BAD, CACHE, CONFIG_HOME, OK, UUID_RE, WARN, find_project, locked, soft_stdout, tr, whole,  # noqa: E402
                     write_json)

FIELDS = ("number,title,url,headRefName,baseRefName,headRefOid,isDraft,isCrossRepository,headRepositoryOwner,"
          "statusCheckRollup")
LIMIT = 20
GH_TIMEOUT = 20
LOG_TIMEOUT = 60
LOG_LINES = 60
LOG_CHARS = 6000
# Проверка, которая ждет другую (needs), появляется у коммита, только когда та прошла. Столько секунд после последней
# прошедшей считаем, что проверки еще идут, иначе "все прошли" пришло бы между двумя
SETTLE = 20
# Проверка с тем же именем, начатая позже, заменяет прошлую. Начатые почти вместе это push и pull_request одного коммита
SAME_PUSH = 60
# О проверках, которые закончились раньше, чем столько секунд назад, при первой встрече не уведомляем: это не новость
FRESH = 15 * 60
SEEN = os.path.join(CACHE, "pr", "seen.json")
SEEN_LIMIT = 200

ESCAPES = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)?|\x1b[@-Z\\-_]")
REPO = re.compile(r"(?:[A-Za-z0-9][A-Za-z0-9.-]*/)?[A-Za-z0-9_][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+")
JOB = re.compile(r"https://([^/\s]+)/([^/\s]+/[^/\s]+)/actions/runs/\d+/job/(\d+)(?:[?#]\S*)?")
# "работа\tшаг\t2026-01-01T10:00:00.1234567Z текст": так gh печатает строку журнала, а сам GitHub только время и текст
LOG_TIME = r"\d{4}-\d\d-\d\dT[\d:.]+Z ?"
LOG_PREFIX = re.compile(rf"^(?:\ufeff?{LOG_TIME}|[^\t\n]*\t[^\t\n]*\t\ufeff?(?:{LOG_TIME})?)")


def cleaned(text):
    """Чужой текст без управляющих последовательностей терминала и невидимых символов (в том числе тех, что меняют
    порядок букв). Перевод строки и табуляция остаются."""
    text = ESCAPES.sub("", whole(text) if isinstance(text, str) else "")
    text = text.replace("\r\n", "\n").replace("\r", "\n").replace("\u2028", "\n").replace("\u2029", "\n")
    return "".join(ch for ch in text if ch in "\n\t" or unicodedata.category(ch) not in ("Cc", "Cf", "Cs", "Co"))


def line(text, limit=200):
    return " ".join(cleaned(text).split())[:limit]


def link(value):
    """Адрес, который можно открыть и вставить в строку ввода: только https и без пробелов."""
    return value if isinstance(value, str) and len(value) <= 500 and re.fullmatch(r"https://[!-~]+", value) else ""


# MARK: какой репозиторий спрашивать


def known_host(repo):
    """github.com или сервер, на который вошли через gh auth login. Другому gh отдал бы GH_ENTERPRISE_TOKEN, а адрес
    в .git/config мог поставить агент."""
    if repo.count("/") == 1:
        return True
    folder = os.environ.get("GH_CONFIG_DIR") or os.path.join(CONFIG_HOME, "gh")
    try:
        with open(os.path.join(folder, "hosts.yml"), encoding="utf-8", errors="replace") as f:
            hosts = re.findall(r"(?m)^([^\s:#]+):", f.read())
    except OSError:
        return False
    return repo.split("/")[0].lower() in (h.lower() for h in hosts)


def usable(repo):
    return repo if repo and REPO.fullmatch(repo) and known_host(repo) else None


def git_settings(root):
    """remote.* и branch.* одним вызовом git."""
    out = {}
    for item in claude_parallel.git(root, "config", "-z", "--get-regexp", r"^(remote|branch)\.").split("\0"):
        key, _, value = item.partition("\n")
        out[key] = value
    return out


def source(root, branch=None):
    """-> (репозиторий, где живут PR, репозиторий ветки, отправлена ли ветка). У форка PR живут в исходном: его называет
    gh repo set-default, а без него remote с именем upstream."""
    conf = git_settings(root)
    names = sorted({k[len("remote."):-len(".url")] for k in conf if k.startswith("remote.") and k.endswith(".url")})
    wanted = (conf.get(f"branch.{branch}.pushremote"), conf.get("remote.pushdefault"), conf.get(f"branch.{branch}.remote"))
    push = next((n for n in wanted if n in names), None) or ("origin" if "origin" in names or len(names) != 1 else names[0])

    def repo(name):
        return usable(claude_parallel.github_repo(conf.get(f"remote.{name}.url")))

    head = repo(push)
    base = None
    for name in names:
        value = conf.get(f"remote.{name}.gh-resolved")
        if value:
            base = repo(name) if value == "base" else usable(value)
            break
    if not base and "upstream" in names:
        base = repo("upstream")
    pushed = bool(branch) and (
        conf.get(f"branch.{branch}.merge") == f"refs/heads/{branch}" and bool(conf.get(f"branch.{branch}.remote"))
        or bool(claude_parallel.git(root, "rev-parse", "--verify", "--quiet", f"refs/remotes/{push}/{branch}")))
    return base or head, head, pushed


# MARK: проверки


def moment(text):
    """Время GitHub в секундах. 0001-01-01 у gh значит, что времени нет."""
    try:
        return max(0, calendar.timegm(time.strptime(text, "%Y-%m-%dT%H:%M:%SZ")))
    except (TypeError, ValueError):
        return 0


def check_state(raw):
    """pass, fail, cancel, skip или pending, как bucket в gh pr checks."""
    value = str(raw.get("state") or (raw.get("conclusion") if raw.get("status") == "COMPLETED" else raw.get("status")) or "")
    return {"SUCCESS": "pass", "SKIPPED": "skip", "NEUTRAL": "skip", "ERROR": "fail", "FAILURE": "fail",
            "TIMED_OUT": "fail", "ACTION_REQUIRED": "fail", "STARTUP_FAILURE": "fail", "CANCELLED": "cancel",
            # GitHub сам бросил проверку, которая не закончилась за две недели: иначе она шла бы вечно
            "STALE": "cancel"}.get(value.upper(), "pending")


def check(raw):
    state = check_state(raw)
    began = moment(raw.get("startedAt"))
    where = link(raw.get("detailsUrl") or raw.get("targetUrl"))
    return {"name": line(raw.get("name") or raw.get("context")) or "?", "workflow": line(raw.get("workflowName")),
            "state": state, "link": where, "log": state in ("fail", "cancel") and JOB.fullmatch(where) is not None,
            # не начатая проверка новее любой начатой
            "began": began or (float("inf") if state == "pending" else 0),
            "ended": moment(raw.get("completedAt")) or began}


def newest(checks):
    """Без проверок, которые потом запустили снова, и без отмененных, если рядом идет такая же."""
    groups = {}
    for c in checks:
        groups.setdefault((c["workflow"], c["name"]), []).append(c)
    out = []
    for group in groups.values():
        last = max(c["began"] for c in group)
        group = [c for c in group if c["began"] == last or last - c["began"] <= SAME_PUSH]
        out += [c for c in group if c["state"] != "cancel"] or group
    return out


ORDER = {"fail": 0, "cancel": 1, "pending": 2, "pass": 3, "skip": 4}


def pull(raw, now=None):
    """PR из ответа gh в том виде, в каком его показывают список и приложение."""
    rollup = raw.get("statusCheckRollup")
    checks = newest([check(c) for c in rollup if isinstance(c, dict)] if isinstance(rollup, list) else [])
    checks.sort(key=lambda c: ORDER[c["state"]])
    states = {c["state"] for c in checks}
    ended = max([c["ended"] for c in checks], default=0)
    if states & {"fail", "cancel"}:
        state = "failed"
    elif "pending" in states or checks and 0 <= (time.time() if now is None else now) - ended < SETTLE:
        state = "running"
    else:
        state = "passed" if checks else "none"
    return {"number": raw["number"], "title": line(raw.get("title")), "url": link(raw.get("url")),
            "branch": line(raw.get("headRefName")), "base": line(raw.get("baseRefName")), "draft": raw.get("isDraft") is True,
            "commit": line(raw.get("headRefOid"), 64), "state": state, "ended": ended,
            "checks": [{k: c[k] for k in ("name", "workflow", "state", "link", "log")} for c in checks]}


def from_branch(raw, base, head):
    """PR именно этой ветки: ветку с тем же именем мог прислать любой форк."""
    if base.lower() == head.lower():
        return not raw.get("isCrossRepository")
    owner = raw.get("headRepositoryOwner")
    return isinstance(owner, dict) and str(owner.get("login")).lower() == head.split("/")[-2].lower()


# MARK: запросы


def answer(state, pulls=(), repo="", error=""):
    return {"state": state, "repo": repo or "", "pulls": list(pulls), "error": error}


def refusal(r):
    """Почему gh не ответил: нет входа или что-то еще (сеть, лимит запросов, нет доступа)."""
    text = claude_parallel.out_of(r)
    if r.returncode == 4 or "gh auth login" in text:
        return "no_auth", tr("В gh нет входа: gh auth login", "gh isn't signed in: gh auth login")
    return "error", line(text, 300) or tr(f"gh завершился с кодом {r.returncode}", f"gh exited with code {r.returncode}")


def ask(root, branch=None):
    """Открытые PR проекта или одной его ветки. state: ok, unpushed (ветки на GitHub нет, спрашивать не о чем),
    no_gh, no_repo, no_auth или error."""
    if not shutil.which("gh"):
        return answer("no_gh", error=tr("Нужен GitHub CLI: brew install gh, потом gh auth login.",
                                        "You need the GitHub CLI: brew install gh, then gh auth login."))
    base, head, pushed = source(root, branch)
    if not base:
        return answer("no_repo", error=tr("Remote проекта не на GitHub или в gh нет входа на этот сервер.",
                                          "The project's remote isn't on GitHub, or gh isn't signed in to that server."))
    if branch and (not head or not pushed):
        return answer("unpushed", repo=base)
    # из корня: в папке проекта gh звал бы git с чужими настройками
    r = claude_parallel.gh("/", "pr", "list", "-R", base, "--state", "open", "--limit", str(LIMIT), "--json", FIELDS,
                           *([f"--head={branch}"] if branch else []), timeout=GH_TIMEOUT)
    if r.returncode:
        state, why = refusal(r)
        return answer(state, repo=base, error=why)
    try:
        found = json.loads(r.stdout)
        found = [x for x in found if isinstance(x, dict) and type(x.get("number")) is int]
    except (ValueError, TypeError):
        return answer("error", repo=base, error=tr("Не понял ответ gh", "Couldn't read gh's answer"))
    if branch:
        found = [x for x in found if from_branch(x, base, head)][:1]
    return answer("ok", [pull(x) for x in found], base)


def log_tail(root, where):
    """Конец журнала упавшей проверки GitHub Actions: -> (текст, ошибка)."""
    m = JOB.fullmatch(where or "")
    repo = (m.group(2) if m.group(1) == "github.com" else f"{m.group(1)}/{m.group(2)}") if m else ""
    base, head, _ = source(root)
    if not repo or repo.lower() not in [r.lower() for r in (base, head) if r]:
        return "", tr("Это не проверка GitHub Actions этого проекта", "This isn't a GitHub Actions check of this project")
    if not shutil.which("gh"):
        return "", tr("Нужен GitHub CLI: brew install gh", "You need the GitHub CLI: brew install gh")
    r = claude_parallel.gh("/", "run", "view", "-R", repo, "--job", m.group(3), "--log-failed", timeout=LOG_TIMEOUT)
    if r.returncode and "still in progress" in claude_parallel.out_of(r):
        # gh ждет конца всего запуска, а о проверке говорим, как только она упала: рядом еще идут другие. Сам GitHub
        # отдает журнал законченной работы сразу
        r = claude_parallel.gh("/", "api", "--hostname", m.group(1),
                               f"repos/{m.group(2)}/actions/jobs/{m.group(3)}/logs", timeout=LOG_TIMEOUT)
        if not r.returncode:
            return tail(to_error(r.stdout)), ""
    if r.returncode:
        return "", refusal(r)[1]
    return tail(r.stdout), ""


def to_error(text):
    """Журнал всей работы до ее последней ошибки: после упавшего шага идет только уборка."""
    at = text.rfind("##[error]")
    return text if at < 0 else text[:at] + text[at:].split("\n", 1)[0]


def tail(text):
    """Последние строки журнала без имени работы, шага и времени в начале каждой."""
    out, size = [], 0
    for row in reversed((text or "").splitlines()[-LOG_LINES * 4:]):
        row = cleaned(LOG_PREFIX.sub("", row)).replace("\n", " ").replace("\t", "    ").rstrip()[:300]
        if not row and (not out or not out[-1]):
            continue
        size += len(row) + 1
        if len(out) == LOG_LINES or size > LOG_CHARS:
            break
        out.append(row)
    return "\n".join(reversed(out)).strip("\n")


# MARK: уведомление


def news(repo, p, now=None):
    """passed или failed, если проверки этого коммита закончились и о них еще не сказали. Иначе None."""
    now = time.time() if now is None else now
    key = f"{repo}#{p['number']}"
    with locked(SEEN):
        try:
            with open(SEEN, encoding="utf-8") as f:
                seen = json.load(f)
        except (OSError, ValueError):
            seen = {}
        seen = {k: v for k, v in seen.items() if isinstance(v, dict)} if isinstance(seen, dict) else {}
        was = seen.get(key, {})
        same = was.get("commit") == p["commit"]
        if same and was.get("told"):
            return None
        done = p["state"] in ("passed", "failed")
        if same and not done:
            return None
        seen.pop(key, None)
        seen[key] = {"commit": p["commit"], "told": done}
        write_json(SEEN, dict(list(seen.items())[-SEEN_LIMIT:]))
    return p["state"] if done and (same or now - p["ended"] <= FRESH) else None


def project_label(root):
    """Имя проекта, и у worktree тоже имя основной папки."""
    common = claude_parallel.git(root, "rev-parse", "--git-common-dir")
    folder = os.path.dirname(os.path.realpath(os.path.join(root, common))) if common else root
    return os.path.basename(folder) or os.path.basename(root)


def note(p, project, tab=""):
    """Что сказать о закончившихся проверках."""
    bad = [c["name"] for c in p["checks"] if c["state"] in ("fail", "cancel")]
    if p["state"] == "failed":
        head = tr("Проверки упали", "Checks failed")
        body = ", ".join(bad[:3]) + (tr(f" и еще {len(bad) - 3}", f" and {len(bad) - 3} more") if len(bad) > 3 else "")
    else:
        head = tr("Проверки прошли", "Checks passed")
        body = tr(f"Всего проверок: {len(p['checks'])}", f"Checks in total: {len(p['checks'])}")
    return {"head": head, "body": body, "project": line(project, 60), "title": f"PR {p['number']}: {p['title']}"[:120],
            "urgent": p["state"] == "failed", "id": "pr-" + hashlib.sha1(p["url"].encode()).hexdigest()[:12],
            "tab": tab if UUID_RE.match(tab or "") else ""}


def start_delivery(job):
    """Отдельным процессом: приложение ждет ответ о проверках, а канал может отвечать долго."""
    child = subprocess.Popen([sys.executable, os.path.abspath(__file__), "--deliver"], stdin=subprocess.PIPE,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, cwd="/")
    with child.stdin:
        child.stdin.write(json.dumps(job).encode())


def deliver(job):
    """Баннер на Mac и каналы на телефон, как у хука агента. На вкладку, на которую и так смотрят, баннера нет."""
    import channels
    import notify
    if not notify.enabled():
        return
    where = f"app:{job['tab']}" if job["tab"] else ""
    if not (where and notify.watching(notify.APP_BUNDLE, where)):
        title = f"{job['project']}: {job['head']}"
        if notify.ensure_app(background=True):
            cm = notify.cm_path()
            click = " ".join(shlex.quote(a) for a in (cm, "focus", where, notify.APP_BUNDLE)) if cm and where else None
            result = notify.post(title, job["title"], job["body"], job["id"], click)
        else:
            result = notify.fallback_post(title, job["title"], job["body"])
        if result != "ok":
            notify.log_error(result)
    notify.send_to(channels.targets(app_tells=False),
                   channels.Message("GitHub", job["head"], job["project"], job["title"], job["body"], urgent=job["urgent"]))


def tell(root, found, tab):
    import notify
    if not notify.enabled():
        return
    for p in found["pulls"]:
        if news(found["repo"], p):
            start_delivery(note(p, project_label(root), tab))


# MARK: команда


def summary(p):
    """"упали 2 из 7", "идут 3 из 7", "все прошли"."""
    states, total = [c["state"] for c in p["checks"]], len(p["checks"])
    if p["state"] == "failed":
        n = states.count("fail") + states.count("cancel")
        return tr(f"проверки упали: {n} из {total}", f"checks failed: {n} of {total}")
    if p["state"] == "running":
        n = states.count("pending")
        return tr(f"проверки идут, осталось {n} из {total}", f"checks running, {n} of {total} left") if n else \
            tr("проверки заканчиваются", "checks are finishing")
    if p["state"] == "passed":
        return tr(f"проверки прошли: {total}", f"checks passed: {total}")
    return tr("проверок нет", "no checks")


def listing(found):
    if not found["pulls"]:
        return tr(f"Открытых PR в {found['repo']} нет.", f"No open PRs in {found['repo']}.")
    rows = [tr(f"Открытые PR {found['repo']}:", f"Open PRs in {found['repo']}:")]
    for p in found["pulls"]:
        mark = {"failed": BAD, "running": WARN, "passed": OK}.get(p["state"], " ")
        draft = tr(", черновик", ", draft") if p["draft"] else ""
        rows.append(f"{mark} {p['number']}  {p['title']}")
        rows.append(f"     {p['branch']} -> {p['base']}{draft}, {summary(p)}")
        rows.append(f"     {p['url']}")
        for c in p["checks"]:
            if c["state"] in ("fail", "cancel"):
                rows.append(f"     {BAD} {c['name']}  {c['link']}".rstrip())
    return "\n".join(rows)


def usage():
    print(tr("agentmeister pr [проект]             открытые PR проекта на GitHub и их проверки\n"
             "agentmeister pr [проект] --branch <ветка>  только PR этой ветки\n"
             "agentmeister pr [проект] --log <ссылка>    конец журнала упавшей проверки GitHub Actions\n"
             "                                     --json тот же ответ в JSON, --notify скажет об упавших или прошедших\n"
             "                                     проверках ветки один раз на коммит (так спрашивает приложение)\n"
             "Нужен GitHub CLI с входом: brew install gh, потом gh auth login.",
             "agentmeister pr [project]            the project's open PRs on GitHub and their checks\n"
             "agentmeister pr [project] --branch <branch>  only the PR of this branch\n"
             "agentmeister pr [project] --log <link>       the end of a failed GitHub Actions check's log\n"
             "                                     --json gives the same answer as JSON, --notify tells about failed or\n"
             "                                     passed checks of the branch once per commit (this is how the app asks)\n"
             "Needs the GitHub CLI, signed in: brew install gh, then gh auth login."))


def main(argv):
    soft_stdout()
    if argv[:1] == ["--deliver"]:
        deliver(json.load(sys.stdin))
        return 0
    if argv and argv[0] in ("-h", "--help", "help"):
        usage()
        return 0
    opts, rest, i = {}, [], 0
    while i < len(argv):
        if argv[i] in ("--branch", "--log", "--tab") and i + 1 < len(argv):
            opts[argv[i]] = argv[i + 1]
            i += 1
        elif argv[i] in ("--json", "--notify"):
            opts[argv[i]] = True
        elif argv[i].startswith("-"):
            usage()
            return 2
        else:
            rest.append(argv[i])
        i += 1
    if len(rest) > 1:
        usage()
        return 2
    as_json = "--json" in opts
    root, err = find_project(rest[0] if rest else None)
    if "--log" in opts:
        text = ""
        if root:
            try:
                text, err = log_tail(root, opts["--log"])
            except (OSError, ValueError, subprocess.SubprocessError) as e:
                err = line(str(e), 300)
        if as_json:
            print(json.dumps({"text": text, "error": err or ""}, ensure_ascii=False))
            return 0
        print(err or text or tr("Журнал пустой", "The log is empty"))
        return 1 if err else 0
    if err:
        found = answer("no_repo", error=err)
    else:
        try:
            found = ask(root, opts.get("--branch"))
            if "--notify" in opts and "--branch" in opts and found["state"] == "ok":
                tell(root, found, opts.get("--tab"))
        # ValueError: не UTF-8 в .git/config, который мог записать кто угодно
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            found = answer("error", error=line(str(e), 300))
    if as_json:
        print(json.dumps(found, ensure_ascii=False))
        return 0
    if found["state"] == "unpushed":
        print(tr("Ветки нет на GitHub.", "The branch isn't on GitHub."))
        return 0
    if found["state"] != "ok":
        print(found["error"])
        return 1
    print(listing(found))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

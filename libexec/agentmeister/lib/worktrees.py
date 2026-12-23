"""Рабочие копии проекта: все его git worktree, кто бы их ни сделал (/parallel, claude --worktree, субагенты, Codex, руки).
agentmeister parallel list --all показывает их, remove, clean и keep работают с одной копией за раз.

Список копий git читает из .git проекта, а туда мог писать агент из песочницы. Поэтому программы из настроек репозитория
здесь не запускаются (quiet_env), а удаляется только папка, которая сама считает себя копией этого проекта (ours).
Отметка "не трогать" лежит в папке proxy: сессиям в песочнице она закрыта."""
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import claude_live  # noqa: E402
import restart_job  # noqa: E402
from mnrhlib import CONFIG, confirm, find_project, tilde, tr  # noqa: E402

KEEP = os.path.join(os.path.dirname(CONFIG), "proxy", "worktrees-keep.json")
# Папки, которые сборка сделает заново. Одного "git их не видит" мало: так же прячут .env и ключи.
BUILD = {"build", ".build", ".gradle", ".kotlin", ".cxx", ".externalNativeBuild", "DerivedData", "Pods", "node_modules",
         "target", "dist", "out", ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache", ".vite", ".angular",
         ".expo", ".dart_tool", "__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache", ".tox", ".nox"}
GIT_LIMIT = 20    # секунд на один вопрос к git
SIZE_LIMIT = 60   # секунд на размеры всех копий сразу
AGENTS = {"claude": "Claude Code", "codex": "Codex", "agy": "Antigravity", "ori": "Ori Code"}


def quiet_env(path):
    """Окружение для git, в котором репозиторий не запустит свои программы, как GitChanges в приложении: fsmonitor и
    фильтры из его настроек выключены, недостающие объекты по сети не докачиваются, index.lock у агента не занимаем."""
    env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_NO_LAZY_FETCH="1")
    config = [("core.fsmonitor", "false"), ("log.showSignature", "false")]
    try:
        out = subprocess.run(["git", "-C", path, "config", "--null", "--show-scope", "--get-regexp",
                              r"^filter\..*\.(clean|smudge|process)$"], capture_output=True, text=True, errors="replace",
                             timeout=GIT_LIMIT, env=env).stdout
    except (OSError, subprocess.TimeoutExpired):
        out = ""
    parts, names = out.split("\0"), set()
    for scope, item in zip(parts[::2], parts[1::2]):
        key = item.split("\n", 1)[0]
        if scope not in ("system", "global") and key.count(".") >= 2:
            names.add(key[len("filter."):key.rindex(".")])
    for name in sorted(names):
        config += [(f"filter.{name}.{key}", "") for key in ("clean", "smudge", "process")] + [(f"filter.{name}.required", "false")]
    env["GIT_CONFIG_COUNT"] = str(len(config))
    for i, (key, value) in enumerate(config):
        env[f"GIT_CONFIG_KEY_{i}"], env[f"GIT_CONFIG_VALUE_{i}"] = key, value
    return env


def ask(env, path, *args, stdin=None):
    """Ответ git или None, если он не ответил."""
    try:
        r = subprocess.run(["git", "-C", path, *args], capture_output=True, text=True, errors="surrogateescape",
                           timeout=GIT_LIMIT, env=env, input=stdin)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return r.stdout if r.returncode == 0 else None


def number(text):
    return int(text) if text and text.strip().isdigit() else None


def parse(out, sep="\0"):
    """git worktree list --porcelain. Первой git всегда называет основную копию."""
    found, cur = [], {}
    for line in out.split(sep):
        key, _, value = line.partition(" ")
        if not line:
            if cur.get("path"):
                found.append(cur)
            cur = {}
        elif key == "worktree":
            cur = {"path": value, "branch": None, "head": None, "locked": None, "bare": False}
        elif cur:
            if key == "HEAD":
                cur["head"] = value
            elif key == "branch":
                cur["branch"] = re.sub("^refs/heads/", "", value)
            elif key == "bare":
                cur["bare"] = True
            elif key == "locked":
                cur["locked"] = value
    for i, e in enumerate(found):
        e["main"] = i == 0
    return found


def worktrees(env, root):
    out = ask(env, root, "worktree", "list", "--porcelain", "-z")
    if out is not None:
        return parse(out)
    return parse((ask(env, root, "worktree", "list", "--porcelain") or "") + "\n", "\n")  # git старше 2.36


def kept():
    data = restart_job.read_private(KEEP) or {}
    return [p for p in data.get("keep") or [] if isinstance(p, str)]


def mark(path, on):
    """Поставить или снять отметку "не трогать". OSError из песочницы proxy: папка закрыта."""
    path = os.path.realpath(path)
    left = [p for p in kept() if p != path]
    restart_job.write_private(KEEP, {"keep": left + ([path] if on else [])})


def foreign_agents():
    """Агенты без реестра сессий (Codex, Antigravity, Ori Code): [(имя, папка)]. Claude Code тоже: его запись могла
    пропасть. None, если узнать не вышло: это не "никого нет"."""
    try:
        out = subprocess.run(["/usr/sbin/lsof", "-w", "-a", "-u", str(os.getuid()), "-d", "cwd",
                              "-c", "/^(" + "|".join(AGENTS) + ")$/", "-Fcn"],
                             capture_output=True, text=True, errors="replace", timeout=GIT_LIMIT).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    found, name = [], None
    for line in out.splitlines():
        if line[:1] == "c":
            name = AGENTS.get(line[1:])
        elif line[:1] == "n" and name:
            found.append((name, line[1:]))
    return found


def sessions():
    """Кто сейчас работает и где: ([(название, папка)], всех ли удалось увидеть)."""
    known = [(claude_live.title(s), os.path.realpath(s["cwd"])) for s in claude_live.live()
             if isinstance(s.get("cwd"), str) and s["cwd"] and "\0" not in s["cwd"]]
    agents = foreign_agents()
    return known + [(name, folder) for name, folder in agents or []
                    if name != AGENTS["claude"] or folder not in [cwd for _, cwd in known]], agents is not None


def inside(path, folder):
    return path == folder or path.startswith(folder.rstrip("/") + "/")


def holds(folder, path):
    """То же, но по самим папкам: одну и ту же записывают разными буквами, диск Mac их не различает, а git и реестр
    сессий хранят путь так, как его набрали."""
    if inside(path, folder):
        return True
    try:
        own = os.stat(folder)
    except OSError:
        return False
    while True:
        try:
            if os.path.samestat(os.stat(path), own):
                return True
        except (OSError, ValueError):
            pass
        up = os.path.dirname(path)
        if up == path:
            return False
        path = up


def ours(env, root, path):
    """Папка считает себя копией именно этого проекта. Запись о ней в .git проекта мог сделать и не git."""
    out = ask(env, path, "rev-parse", "--show-toplevel", "--git-common-dir")
    common = ask(env, root, "rev-parse", "--git-common-dir")
    if not out or not common or len(out.splitlines()) != 2:
        return False
    top, mine = out.splitlines()
    return os.path.realpath(top) == os.path.realpath(path) and \
        os.path.realpath(os.path.join(path, mine)) == os.path.realpath(os.path.join(root, common.strip()))


def default_branch(env, root, main):
    """Основная ветка: как на сервере, иначе main или master, иначе та, что в основной копии."""
    head = (ask(env, root, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD") or "").strip()
    if head.startswith("origin/"):
        return head[len("origin/"):]
    for name in ("main", "master"):
        if ask(env, root, "rev-parse", "--verify", "--quiet", f"refs/heads/{name}") is not None:
            return name
    return main.get("branch")


def unmerged(env, root, head, base):
    """Сколько коммитов нет в основной ветке, ни в здешней, ни в той, что на сервере. Перенесенные через rebase не в
    счет: git узнает их по содержанию. None, если сравнить не с чем."""
    found = []
    for ref in (f"refs/heads/{base}", f"refs/remotes/origin/{base}"):
        if ask(env, root, "rev-parse", "--verify", "--quiet", ref) is not None:
            n = number(ask(env, root, "rev-list", "--count", "--cherry-pick", "--right-only", f"{ref}...{head}"))
            found.append(number(ask(env, root, "rev-list", "--count", f"{ref}..{head}")) if n is None else n)
    found = [n for n in found if n is not None]
    return min(found) if found else None


def changed_files(env, path):
    """Пути незакоммиченных файлов, None, если git не ответил. Подмодули снаружи: до их настроек запреты не доходят."""
    out = ask(env, path, "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=dirty")
    if out is None:
        return None
    parts, files = iter(out.split("\0")), []
    for part in parts:
        if len(part) > 3:
            files.append(part[3:])
            if part[0] in "RC":  # следом старое имя
                next(parts, None)
    return files


def touched(path, git_dir, files):
    """Когда копию меняли: последний коммит или переключение ветки и правки файлов, которых в коммите еще нет."""
    times = []
    log = os.path.join(git_dir, "logs", "HEAD")
    names = [log if os.path.exists(log) else os.path.join(git_dir, "HEAD")] if git_dir else []
    for name in names + [os.path.join(path, f) for f in (files or [])[:200]]:
        try:
            times.append(os.lstat(name).st_mtime)
        except OSError:
            pass
    return max(times) if times else None


def offline(path):
    """Папка на диске, который сейчас не подключен: копия цела, просто ее не видно."""
    parts = path.split("/")
    return len(parts) > 3 and parts[1] == "Volumes" and not os.path.isdir("/Volumes/" + parts[2])


def inspect(env, root, e, others, base, live, keep):
    path = os.path.realpath(e["path"])
    nested = [o for o in others if o != path and holds(path, o)]
    out = dict(e, path=path, missing=not os.path.isdir(path), offline=offline(path), keep=path in keep, task=False,
               base=None, unmerged=None, lost=0, dirty=0, changed=None, submodules=False, nested=len(nested),
               # сессия во вложенной копии работает со своими файлами, но удаление этой папки снесло бы и ее
               sessions=[name for name, cwd in live if holds(path, cwd) and not (e["main"] and any(holds(o, cwd) for o in nested))])
    branch, head = e["branch"], e["head"]
    if branch:
        own = (ask(env, root, "config", f"branch.{branch}.mnrhBase") or "").strip()
        out["task"] = bool(own) and not e["main"]
        base = own if out["task"] else base
    if head and base and branch != base and set(head) != {"0"}:
        out["base"], out["unmerged"] = base, unmerged(env, root, head, base)
    if head and not branch and not e["main"]:
        # без ветки: коммиты, до которых после удаления не добраться, даже если папки уже нет
        out["lost"] = number(ask(env, root, "rev-list", "--count", head, "--not", "--branches", "--tags", "--remotes"))
    if out["missing"] or e["bare"]:
        return out
    if not e["main"] and not ours(env, root, path):
        return dict(out, foreign=True, dirty=None)
    env = quiet_env(path)  # у worktree бывают и свои настройки
    git_dir = (ask(env, path, "rev-parse", "--absolute-git-dir") or "").strip()
    try:
        out["submodules"] = not e["main"] and bool(git_dir) and bool(os.listdir(os.path.join(git_dir, "modules")))
    except OSError:
        pass
    files = changed_files(env, path)
    out["dirty"] = None if files is None else len(files)
    out["changed"] = touched(path, git_dir, files)
    return out


def load(project=None, cwd=None):
    """-> (основная папка, копии, ошибка)"""
    root, err = find_project(project, cwd)
    if err:
        return None, [], err
    env = quiet_env(root)
    found = worktrees(env, root)
    if not found:
        return None, [], tr(f"{tilde(root)}: не git-репозиторий", f"{tilde(root)} is not a git repository")
    main, (live, sure), keep = found[0], sessions(), kept()
    root = os.path.realpath(main["path"])
    others = [os.path.realpath(e["path"]) for e in found]
    base = default_branch(env, root, main)
    with ThreadPoolExecutor(6) as pool:
        return root, [dict(e, unsure=not sure) for e in
                      pool.map(lambda e: inspect(env, root, e, others, base, live, keep), found)], None


def build_dirs(env, path, others):
    """Папки сборки, которые git не хранит: имя из BUILD, внутри нет ни файлов из git, ни другой рабочей копии,
    ни отдельного репозитория. Игнорируется сама папка: ls-files называет и ту, где игнорируются только файлы, а это
    бывает один .env в dist."""
    out = ask(env, path, "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory")
    found = {}
    for name in (out or "").split("\0"):
        full = os.path.join(path, name.rstrip("/"))
        if name.endswith("/") and os.path.basename(full) in BUILD and os.path.isdir(full) and os.path.realpath(full) == full \
                and not os.path.lexists(os.path.join(full, ".git")) and not any(inside(o, full) for o in others):
            found[full] = True
    if found:
        ignored = (ask(env, path, "check-ignore", "-z", "--stdin", stdin="\0".join(found)) or "").split("\0")
        found = {full: True for full in found if full in ignored}
        tracked = ask(env, path, "ls-files", "-z")
        if tracked is None:
            return []
        for name in tracked.split("\0"):
            up = os.path.dirname(name)
            while up:
                found.pop(os.path.join(path, up), None)
                up = os.path.dirname(up)
    return sorted(found)


def measure(path, skip, builds, deadline):
    """Место на диске: (всего, {папка сборки: сколько в ней}). None, если не успели к сроку. Вложенные рабочие копии
    (skip) считаются сами по себе."""
    total, parts, links = 0, dict.fromkeys(builds, 0), set()
    try:
        disk = os.lstat(path).st_dev
    except OSError:
        return None
    stack = [(path, None)]
    while stack:
        if time.monotonic() > deadline:
            return None
        folder, part = stack.pop()
        try:
            items = os.scandir(folder)
        except OSError:
            continue
        with items:
            for item in items:
                try:
                    st = item.stat(follow_symlinks=False)
                    is_dir = item.is_dir(follow_symlinks=False)
                except OSError:
                    continue
                own = part
                if is_dir:
                    if item.path in skip or st.st_dev != disk:
                        continue
                    own = part or (item.path if item.path in parts else None)
                    stack.append((item.path, own))
                elif st.st_nlink > 1:
                    if st.st_ino in links:
                        continue
                    links.add(st.st_ino)
                total += st.st_blocks * 512
                if own:
                    parts[own] += st.st_blocks * 512
    return total, parts


def add_sizes(root, es, limit=SIZE_LIMIT):
    """Дописать копиям size и build. Что не успели посчитать, остается без размера."""
    env, deadline, others = quiet_env(root), time.monotonic() + limit, {e["path"] for e in es}

    def size(e):
        if e["missing"] or e["bare"] or e.get("foreign"):
            return
        builds = build_dirs(env, e["path"], others)
        found = measure(e["path"], others - {e["path"]}, builds, deadline)
        if found:
            e["size"] = found[0]
            e["build"] = [{"path": os.path.relpath(p, e["path"]), "size": n} for p, n in found[1].items() if n]

    with ThreadPoolExecutor(4) as pool:
        list(pool.map(size, es))


def label(e):
    return e["branch"] or (tr("без ветки ", "no branch ") + e["head"][:7] if e["head"] else os.path.basename(e["path"]))


def facts(e):
    """Состояние копии словами, для списка."""
    from session_store import ago, fmt_size
    out = []
    if e["main"]:
        out.append(tr("основная", "main copy"))
    if e.get("foreign"):
        out.append(tr("не похожа на копию этого проекта", "doesn't look like a copy of this project"))
    if e["offline"]:
        out.append(tr("диск не подключен", "its disk isn't connected"))
    elif e["missing"]:
        out.append(tr("папки уже нет", "the folder is gone"))
    if e.get("size"):
        out.append(fmt_size(e["size"]))
        builds = sum(b["size"] for b in e["build"])
        if builds:
            out.append(tr(f"из них сборка {fmt_size(builds)}", f"{fmt_size(builds)} of it build files"))
    if e["changed"]:
        out.append(tr(f"изменена {ago(e['changed'])}", f"changed {ago(e['changed'])}"))
    if e["dirty"] or e["dirty"] is None and not e.get("foreign"):
        n = "?" if e["dirty"] is None else e["dirty"]
        out.append(tr(f"незакоммичено {n}", f"{n} uncommitted"))
    if e["base"]:
        out.append(tr(f"не сравнить с {e['base']}", f"can't compare with {e['base']}") if e["unmerged"] is None else
                   tr(f"все коммиты есть в {e['base']}", f"all commits are in {e['base']}") if not e["unmerged"] and not e["branch"] else
                   tr(f"влита в {e['base']}", f"merged into {e['base']}") if not e["unmerged"] else
                   tr(f"коммитов не в {e['base']}: {e['unmerged']}", f"commits not in {e['base']}: {e['unmerged']}"))
    if e["sessions"]:
        out.append(tr("работает ", "running: ") + ", ".join(quoted(claude_live.shown(s)) for s in e["sessions"][:3]))
    if e["locked"] is not None:
        out.append(tr("заперта git", "locked by git"))
    if e["keep"]:
        out.append(tr("не трогать", "don't touch"))
    return ", ".join(out)


def quoted(text):
    return tr(f"«{text}»", f'"{text}"')


def listing(root, es):
    lines = [tr(f"Рабочие копии {os.path.basename(root)} ({len(es)}):", f"Working copies of {os.path.basename(root)} ({len(es)}):")]
    for e in es:
        lines.append(f"  {label(e)}  {tilde(e['path'])}")
        lines.append(f"    {facts(e)}")
    lines.append(tr("Убрать одну: agentmeister parallel remove <ветка или путь>. Только сборку: parallel clean. "
                    "Не трогать: parallel keep.",
                    "Remove one: agentmeister parallel remove <branch or path>. Build files only: parallel clean. "
                    "Don't touch: parallel keep."))
    return "\n".join(claude_live.shown(line) for line in lines)


def choose(es, target):
    """Копия по пути, ветке или имени папки. -> (копия, ошибка)"""
    path = os.path.realpath(os.path.expanduser(target)) if target else None
    for match in (lambda e: e["path"] == path, lambda e: e["branch"] == target,
                  lambda e: os.path.basename(e["path"]) == target or (e["branch"] or "").endswith("/" + target)):
        hits = [e for e in es if target and match(e)]
        if len(hits) == 1:
            return hits[0], None
        if hits:
            break
    names = ", ".join(label(e) for e in es)
    return None, claude_live.shown(tr(f"Нет рабочей копии {quoted(target)}. Есть: {names}.",
                                      f"No working copy {quoted(target)}. There are: {names}."))


def marked(path):
    """Папка отмечена "не трогать": почему ее не убрать, или None. Спрашивают и merge, drop, pr: они тоже ее удаляют."""
    return mark_note(path) if os.path.realpath(path) in kept() else None


def mark_note(path):
    where = claude_live.shown(tilde(path))
    return tr(f"{where} отмечена «не трогать». Снять отметку: agentmeister parallel keep {where} --off",
              f"{where} is marked \"don't touch\". To clear the mark: agentmeister parallel keep {where} --off")


def refusal(e, removing=True):
    """Почему копию трогать нельзя, или None."""
    where = claude_live.shown(tilde(e["path"]))
    if removing and e["main"]:
        return tr(f"{where} это основная рабочая копия, ее убрать нельзя.", f"{where} is the main working copy, it can't be removed.")
    if e["sessions"]:
        names = ", ".join(quoted(claude_live.shown(s)) for s in e["sessions"][:3])
        return tr(f"В {where} сейчас работает {names}. Сначала закрой.", f"Running in {where}: {names}. Close it first.")
    if e["unsure"] and not e["missing"]:
        return tr(f"Не удалось узнать, работает ли в {where} агент. Попробуй еще раз.",
                  f"Couldn't find out whether an agent is running in {where}. Try again.")
    if e["keep"]:
        return mark_note(e["path"])
    if e["offline"]:
        return tr(f"Диск с {where} не подключен.", f"The disk with {where} isn't connected.")
    if e.get("foreign") or e["bare"] or (e["missing"] and not removing):
        return tr(f"{where} не похожа на рабочую копию этого проекта, не трогаю.",
                  f"{where} doesn't look like a working copy of this project, leaving it alone.")
    if removing and e["locked"] is not None:
        why = f": {claude_live.shown(e['locked'])[:200]}" if e["locked"] else ""
        return tr(f"{where} заперта git{why}. Отпереть: git worktree unlock {where}",
                  f"{where} is locked by git{why}. To unlock: git worktree unlock {where}")
    if removing and e["nested"]:
        return tr(f"Внутри {where} лежит другая рабочая копия, сначала убери ее.",
                  f"There is another working copy inside {where}, remove that one first.")
    return None


def losses(e):
    """Что пропадет вместе с папкой."""
    out = []
    if e["dirty"] is None:
        out.append(tr("не удалось узнать, что в ней не закоммичено", "couldn't find out what is uncommitted in it"))
    elif e["dirty"]:
        out.append(tr(f"незакоммиченных файлов: {e['dirty']}", f"uncommitted files: {e['dirty']}"))
    if e["lost"] is None:
        out.append(tr("не удалось узнать, есть ли коммиты вне веток", "couldn't find out whether it has commits outside branches"))
    elif e["lost"]:
        out.append(tr(f"коммитов, которых нет ни в одной ветке: {e['lost']}", f"commits that are in no branch: {e['lost']}"))
    if e["submodules"]:
        out.append(tr("изменения в подмодулях, их не проверить", "changes in submodules, which can't be checked"))
    return out


def branch_fate(e):
    """Что будет с веткой, или пусто."""
    if not e["branch"]:
        return ""
    name = claude_live.shown(e["branch"])
    if e["unmerged"]:
        return tr(f"Ветка {name} останется, в ней коммитов не из {e['base']}: {e['unmerged']}.",
                  f"The branch {name} stays, it has commits not in {e['base']}: {e['unmerged']}.")
    if e["task"] and e["unmerged"] == 0:
        return tr(f"Ветка {name} влита в {e['base']} и тоже удалится.", f"The branch {name} is merged into {e['base']} and is deleted too.")
    return tr(f"Ветка {name} останется.", f"The branch {name} stays.")


def grew(e, seen):
    """После вопроса в копии появилось то, чего он не называл. Неизвестное было названо неизвестным."""
    return any(was is not None and (now is None or now > was) for now, was in zip((e["dirty"], e["lost"]), seen))


def remove(target, project=None, cwd=None, force=False, yes=False, seen=None):
    """Убрать одну копию. Без force сначала вопрос с тем, что пропадет. seen: (незакоммичено, коммитов вне веток) из
    вопроса, который уже задало приложение: согласились только на это."""
    import claude_parallel
    root, es, err = load(project, cwd)
    e, err = (None, err) if err else choose(es, target)
    stop = err or refusal(e)
    if stop:
        return stop, True
    where = claude_live.shown(tilde(e["path"]))
    if not force:
        lose = losses(e)
        if lose and not sys.stdin.isatty():
            return tr(f"Не убрал {where}, вместе с папкой пропадет: {'; '.join(lose)}. Если не нужно, повтори с --force.",
                      f"Didn't remove {where}, this would go with the folder: {'; '.join(lose)}. If you don't need it, "
                      f"repeat with --force."), True
        print(tr(f"Папка {where} удалится целиком, вместе с настройками и сборкой, которых нет в git.",
                 f"The whole folder {where} is deleted, with the settings and build files that git doesn't have."))
        print(tr("Пропадет: ", "This will be lost: ") + "; ".join(lose) + "." if lose else
              tr("Незакоммиченного в ней нет.", "Nothing in it is uncommitted."))
        if branch_fate(e):
            print(branch_fate(e))
        if not confirm(tr("Убрать рабочую копию?", "Remove the working copy?"), yes and not lose):
            return tr("Оставил как есть.", "Left as it is."), False
        seen = (e["dirty"], e["lost"])
        # пока вопрос висел, там могли начать работать, а ветку открыть в другой папке: ищем по пути
        root, es, err = load(project, cwd)
        e, err = (None, err) if err else choose(es, e["path"])
        stop = err or refusal(e)
        if stop:
            return stop, True
    if seen is not None and grew(e, seen):
        return tr(f"Пока ты отвечал, в {where} появилось новое: {'; '.join(losses(e))}. Не убрал, посмотри еще раз.",
                  f"Something new appeared in {where} while you were answering: {'; '.join(losses(e))}. "
                  f"Didn't remove it, look again."), True
    if e["task"] and e["unmerged"] == 0:
        left = claude_parallel.forget_task(root, e, merged_into=e["base"])
        if left:
            return tr(f"Убрал {where} не полностью: ", f"Couldn't fully remove {where}: ") + "; ".join(left) + ".", os.path.isdir(e["path"])
        return tr(f"Убрал {where} и ветку {e['branch']}.", f"Removed {where} and the branch {e['branch']}."), False
    why = claude_parallel.remove_folder(root, e["path"])
    if why:
        return tr(f"Не убрал {where}: {why}", f"Couldn't remove {where}: {why}"), True
    return " ".join(filter(None, [tr(f"Убрал {where}.", f"Removed {where}."), branch_fate(e)])), False


def clean(target, project=None, cwd=None, yes=False):
    """Удалить файлы сборки одной копии."""
    from session_store import fmt_size
    root, es, err = load(project, cwd)
    e, err = (None, err) if err else choose(es, target)
    stop = err or refusal(e, removing=False)
    if stop:
        return stop, True
    where, env, others = claude_live.shown(tilde(e["path"])), quiet_env(root), {o["path"] for o in es}
    builds = build_dirs(env, e["path"], others)
    if not builds:
        return tr(f"В {where} нет файлов сборки.", f"There are no build files in {where}."), False
    found = measure(e["path"], others - {e["path"]}, builds, time.monotonic() + GIT_LIMIT)
    sizes = found[1] if found else {}
    if not yes:
        print(tr(f"Сборка в {where}, git ее не хранит:", f"Build files in {where}, git doesn't keep them:"))
        for path in builds:
            print("  " + claude_live.shown(os.path.relpath(path, e["path"])) + (f"  {fmt_size(sizes[path])}" if path in sizes else ""))
    if not confirm(tr("Удалить?", "Delete?"), yes):
        return tr("Оставил как есть.", "Left as it is."), False
    if not yes:
        # пока вопрос висел, там могли начать работать
        _, es, err = load(project, cwd)
        e, err = (None, err) if err else choose(es, e["path"])
        stop = err or refusal(e, removing=False)
        if stop:
            return stop, True
    left, freed = [], 0
    for path in builds:
        # родительскую папку могли подменить ссылкой, пока висел вопрос
        if os.path.realpath(path) != path:
            continue
        shutil.rmtree(path, ignore_errors=True)
        if os.path.lexists(path):
            left.append(os.path.relpath(path, e["path"]))
        else:
            freed += sizes.get(path, 0)
    if left:
        names = claude_live.shown(", ".join(left[:5]))
        return tr(f"Удалилось не все, осталось: {names}", f"Couldn't delete everything, still there: {names}"), True
    size = f", {fmt_size(freed)}" if freed else ""
    return tr(f"Удалил сборку в {where}{size}.", f"Deleted the build files in {where}{size}."), False


def keep(target, project=None, cwd=None, on=True):
    root, es, err = load(project, cwd)
    e, err = (None, err) if err else choose(es, target)
    if err:
        return err, True
    where = claude_live.shown(tilde(e["path"]))
    try:
        mark(e["path"], on)
    except OSError:
        return tr("Из сессии через proxy отметку не поменять: выполни в обычном терминале или поставь в приложении.",
                  "A proxied session can't change this mark: run it in a regular terminal or set it in the app."), True
    return (tr(f"{where} отмечена «не трогать».", f"{where} is marked \"don't touch\".") if on else
            tr(f"С {where} снята отметка «не трогать».", f"The \"don't touch\" mark is cleared from {where}.")), False


def seen_counts(text):
    """--seen 3,0: что назвал вопрос приложения, "?" вместо неизвестного. None, если не разобрать."""
    parts = (text or "").split(",")
    if len(parts) != 2 or not all(p == "?" or p.isdigit() for p in parts):
        return None
    return tuple(None if p == "?" else int(p) for p in parts)


def show(project=None, cwd=None, as_json=False, sizes=False):
    root, es, err = load(project, cwd)
    if err:
        return json.dumps({"error": err}, ensure_ascii=False) if as_json else err, True
    if sizes or not as_json:
        add_sizes(root, es)
    if as_json:
        text = json.dumps({"root": root, "worktrees": es}, ensure_ascii=False)
        return text.encode("utf-8", "replace").decode("utf-8"), False
    return listing(root, es), False

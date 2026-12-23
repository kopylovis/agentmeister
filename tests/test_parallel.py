import contextlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import claude_parallel as p  # noqa: E402

# Поддельный gh: пишет вызовы в calls.log, отвечает по файлам в FAKE_GH_STATE и «сливает» PR прямо в голый репозиторий
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys
state = os.environ["FAKE_GH_STATE"]
args = sys.argv[1:]
with open(os.path.join(state, "calls.log"), "a") as f:
    f.write(json.dumps(args) + "\n")
def read(name, default=""):
    try:
        with open(os.path.join(state, name)) as f:
            return f.read()
    except OSError:
        return default
def arg(flag):
    return args[args.index(flag) + 1] if flag in args else None
cmd = args[:2]
if cmd == ["pr", "list"]:
    print(read("open.json", "[]"))
elif cmd == ["pr", "create"]:
    with open(os.path.join(state, "head"), "w") as f:
        f.write(arg("--head"))
    with open(os.path.join(state, "open.json"), "w") as f:
        json.dump([{"number": 7, "url": "https://github.com/acme/demo/pull/7"}], f)
    print("https://github.com/acme/demo/pull/7")
elif cmd == ["pr", "checks"]:
    if "--watch" in args:
        sys.exit(int(read("watch_rc", "0")))
    checks = read("checks.json")
    if not checks:
        sys.stderr.write("no checks reported on the 'x' branch\n")
        sys.exit(1)
    print(checks)
elif cmd == ["pr", "merge"]:
    bare, head = os.environ["FAKE_GH_BARE"], read("head") or json.loads(read("open.json"))[0]["head"]
    git = ["git", "--git-dir", bare]
    want = arg("--match-head-commit")
    if want and subprocess.run(git + ["rev-parse", "refs/heads/" + head], capture_output=True, text=True).stdout.strip() != want:
        sys.stderr.write("head branch was modified\n")
        sys.exit(1)
    subprocess.run(git + ["update-ref", "refs/heads/main", "refs/heads/" + head], check=True)
    subprocess.run(git + ["update-ref", "-d", "refs/heads/" + head], check=True)
else:
    sys.exit(3)
'''


def sh(cwd, *args):
    return subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, check=True).stdout.strip()


class ParallelFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.env = dict(os.environ)
        gitconf = os.path.join(self.tmp, "gitconfig")
        open(gitconf, "w").close()
        bindir = os.path.join(self.tmp, "bin")
        os.makedirs(bindir)
        with open(os.path.join(bindir, "gh"), "w") as f:
            f.write(FAKE_GH)
        os.chmod(os.path.join(bindir, "gh"), 0o755)
        self.state = os.path.join(self.tmp, "state")
        os.makedirs(self.state)
        self.bare = os.path.join(self.tmp, "origin.git")
        self.dev = os.path.join(self.tmp, "dev")
        self.root = os.path.join(self.dev, "demo")
        os.environ.update({
            "GIT_CONFIG_GLOBAL": gitconf, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com",
            "PATH": bindir + os.pathsep + os.environ["PATH"],
            "MNRH_PROJECTS": self.dev, "FAKE_GH_STATE": self.state, "FAKE_GH_BARE": self.bare})
        self.claude_home = p.CLAUDE_HOME
        p.CLAUDE_HOME = os.path.join(self.tmp, "claude")
        os.makedirs(os.path.join(p.CLAUDE_HOME, "sessions"))
        self.waits = p.CHECKS_APPEAR, p.CHECKS_APPEAR_ACTIONS, p.CHECKS_APPEAR_PR
        p.CHECKS_APPEAR = p.CHECKS_APPEAR_ACTIONS = p.CHECKS_APPEAR_PR = 0

        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", self.bare], check=True)
        os.makedirs(self.dev)
        subprocess.run(["git", "clone", "-q", self.bare, self.root], check=True, capture_output=True)
        sh(self.root, "symbolic-ref", "HEAD", "refs/heads/main")
        self.commit(self.root, "README", "hi\n")
        sh(self.root, "push", "-q", "-u", "origin", "main")
        # remote похож на GitHub, а ходит в локальный голый репозиторий
        sh(self.root, "config", "remote.origin.url", "https://github.com/acme/demo.git")
        sh(self.root, "config", f"url.{self.bare}.insteadOf", "https://github.com/acme/demo.git")

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.env)
        p.CLAUDE_HOME = self.claude_home
        p.CHECKS_APPEAR, p.CHECKS_APPEAR_ACTIONS, p.CHECKS_APPEAR_PR = self.waits
        shutil.rmtree(self.tmp, ignore_errors=True)

    def commit(self, cwd, name, text):
        with open(os.path.join(cwd, name), "w") as f:
            f.write(text)
        sh(cwd, "add", name)
        sh(cwd, "commit", "-q", "-m", f"add {name}")

    def task(self, name="parallel/fix"):
        path = os.path.join(p.worktree_root(self.root), name.replace("/", "-"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        sh(self.root, "worktree", "add", "-q", "-b", name, path, "HEAD")
        sh(self.root, "config", f"branch.{name}.mnrhBase", "main")
        self.commit(path, "fix.txt", "fixed\n")
        return path

    def calls(self):
        try:
            with open(os.path.join(self.state, "calls.log")) as f:
                return [json.loads(line) for line in f]
        except OSError:
            return []

    def merges(self):
        return [c for c in self.calls() if c[:2] == ["pr", "merge"]]

    def put(self, name, text):
        with open(os.path.join(self.state, name), "w") as f:
            f.write(text)

    def run_pr(self, merge=True):
        log = []
        text, bad = p.pr("fix", self.root, merge=merge, log=log.append)
        return "\n".join(log + [text]), bad


class ParallelPr(ParallelFixture):
    def test_no_merge_pushes_and_opens_pr(self):
        path = self.task()
        text, bad = self.run_pr(merge=False)
        self.assertFalse(bad, text)
        self.assertIn("PR #7", text)
        self.assertTrue(sh(self.bare, "rev-parse", "--verify", "refs/heads/parallel/fix"))
        create = [c for c in self.calls() if c[:2] == ["pr", "create"]][0]
        self.assertEqual(create[create.index("--base") + 1], "main")
        self.assertIn("--fill", create)
        self.assertEqual(self.merges(), [])
        self.assertTrue(os.path.isdir(path))
        self.assertEqual(sh(self.bare, "tag"), "")

    def test_no_checks_merges_with_rebase_and_cleans_up(self):
        path = self.task()
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        merge = self.merges()[0]
        self.assertIn("--rebase", merge)
        self.assertIn("--delete-branch", merge)
        self.assertIn("-R", merge)  # с -R gh не трогает локальную ветку, её убирает agentmeister
        self.assertFalse(os.path.exists(path))
        self.assertEqual(sh(self.root, "branch", "--list", "parallel/fix"), "")
        self.assertTrue(os.path.isfile(os.path.join(self.root, "fix.txt")), text)
        self.assertIn("Подтянул main", text)
        self.assertEqual(p.entries(self.root), [])

    def test_merge_commits_on_base_choose_merge(self):
        sh(self.root, "checkout", "-q", "-b", "side")
        self.commit(self.root, "side.txt", "s\n")
        sh(self.root, "checkout", "-q", "main")
        sh(self.root, "merge", "-q", "--no-ff", "--no-edit", "side")
        sh(self.root, "push", "-q", "origin", "main")
        self.task()
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        self.assertIn("--merge", self.merges()[0])

    def test_failed_ci_keeps_worktree(self):
        path = self.task()
        self.put("checks.json", json.dumps([{"name": "build", "bucket": "fail", "link": "https://ci/1"},
                                            {"name": "lint", "bucket": "pass", "link": ""}]))
        self.put("watch_rc", "1")
        text, bad = self.run_pr()
        self.assertTrue(bad)
        self.assertIn("build: fail https://ci/1", text)
        self.assertNotIn("lint", text)
        self.assertEqual(self.merges(), [])
        self.assertTrue(os.path.isdir(path))
        self.assertTrue(sh(self.root, "branch", "--list", "parallel/fix"))

    def test_passing_ci_merges(self):
        self.task()
        self.put("checks.json", json.dumps([{"name": "build", "bucket": "pass", "link": ""}]))
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        self.assertIn("CI прошёл", text)
        self.assertTrue(any("--watch" in c for c in self.calls()))
        self.assertEqual(len(self.merges()), 1)

    def test_open_pr_is_reused(self):
        self.task()
        self.put("open.json", json.dumps([{"number": 3, "url": "https://github.com/acme/demo/pull/3",
                                           "head": "parallel/fix"}]))
        text, bad = self.run_pr(merge=False)
        self.assertFalse(bad, text)
        self.assertIn("PR #3", text)
        self.assertFalse([c for c in self.calls() if c[:2] == ["pr", "create"]])

    def test_refuses_dirty_worktree(self):
        path = self.task()
        with open(os.path.join(path, "fix.txt"), "a") as f:
            f.write("more\n")
        text, bad = self.run_pr()
        self.assertTrue(bad)
        self.assertIn("незакоммичено", text)
        self.assertEqual(self.calls(), [])

    def test_refuses_while_claude_runs_there(self):
        path = self.task()
        with open(os.path.join(p.CLAUDE_HOME, "sessions", "1.json"), "w") as f:
            json.dump({"cwd": path, "pid": os.getpid()}, f)
        text, bad = self.run_pr()
        self.assertTrue(bad)
        self.assertIn("работает Claude", text)
        self.assertEqual(self.calls(), [])

    def test_mcp_action_pr(self):
        self.task()
        text, bad = p.handle("parallel_finish", {"branch": "fix", "action": "pr", "no_merge": True,
                                                 "project": self.root})
        self.assertFalse(bad, text)
        self.assertIn("Открыл PR", text)
        self.assertEqual(self.merges(), [])

    def test_merge_is_pinned_to_the_pushed_commit(self):
        path = self.task()
        head = sh(path, "rev-parse", "HEAD")
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        merge = self.merges()[0]
        self.assertEqual(merge[merge.index("--match-head-commit") + 1], head)

    def during_ci(self, change):
        real = p.pr_checks

        def checks(repo, num, path, log):
            change(path)
            return True, True, ""
        p.pr_checks = checks
        self.addCleanup(setattr, p, "pr_checks", real)

    def test_commit_made_during_ci_keeps_worktree_and_branch(self):
        path = self.task()
        self.during_ci(lambda path: self.commit(path, "late.txt", "late\n"))
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        self.assertEqual(len(self.merges()), 1)
        self.assertIn("оставил", text)
        self.assertIn("коммиты, которых нет в PR", text)
        self.assertTrue(os.path.isfile(os.path.join(path, "late.txt")))
        self.assertTrue(sh(self.root, "branch", "--list", "parallel/fix"))

    def test_dirty_or_reopened_worktree_after_ci_is_kept(self):
        path = self.task()

        def change(path):
            with open(os.path.join(path, "wip.txt"), "w") as f:
                f.write("wip\n")
            with open(os.path.join(p.CLAUDE_HOME, "sessions", "1.json"), "w") as f:
                json.dump({"cwd": path, "pid": os.getpid()}, f)
        self.during_ci(change)
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        self.assertIn("незакоммичено файлов: 1", text)
        self.assertIn("снова работает Claude", text)
        self.assertTrue(os.path.isfile(os.path.join(path, "wip.txt")))

    def workflow(self, path, text):
        os.makedirs(os.path.join(path, ".github", "workflows"))
        self.commit(path, ".github/workflows/ci.yml", text)

    def test_pull_request_workflow_without_checks_is_not_merged(self):
        path = self.task()
        self.workflow(path, "# runs on push only? no:\non:\n  pull_request:\n    branches: [main]\njobs: {}\n")
        text, bad = self.run_pr()
        self.assertTrue(bad, text)
        self.assertIn("ci.yml", text)
        self.assertEqual(self.merges(), [])
        self.assertTrue(os.path.isdir(path))

    def test_push_only_workflow_without_checks_merges(self):
        path = self.task()
        self.workflow(path, "on:\n  push:\n    branches: [main]  # not pull_request\njobs: {}\n")
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        self.assertEqual(len(self.merges()), 1)

    def test_drop_refuses_work_without_force(self):
        path = self.task()
        with open(os.path.join(path, "wip.txt"), "w") as f:
            f.write("wip\n")
        text, bad = p.finish("fix", "drop", self.root)
        self.assertTrue(bad, text)
        self.assertIn("незакоммичено файлов 1", text)
        self.assertIn("коммитов не влито в main: 1", text)
        self.assertTrue(os.path.isdir(path))
        text, bad = p.handle("parallel_finish", {"branch": "fix", "action": "drop", "project": self.root})
        self.assertTrue(bad, text)
        self.assertTrue(os.path.isdir(path))
        text, bad = p.handle("parallel_finish", {"branch": "fix", "action": "drop", "project": self.root,
                                                 "force": True})
        self.assertFalse(bad, text)
        self.assertFalse(os.path.exists(path))
        self.assertEqual(sh(self.root, "branch", "--list", "parallel/fix"), "")

    def test_failed_git_status_is_not_a_clean_worktree(self):
        path = self.task()
        sh(self.root, "config", "branch.parallel/fix.mnrhBase", "parallel/fix")  # коммитов поверх базы нет
        with open(os.path.join(path, "wip.txt"), "w") as f:
            f.write("wip\n")
        index = sh(path, "rev-parse", "--git-path", "index").strip()
        with open(os.path.join(path, index), "wb") as f:
            f.write(b"broken")
        for action in ("drop", "merge", "pr"):
            text, bad = p.handle("parallel_finish", {"branch": "fix", "action": action, "project": self.root})
            self.assertTrue(bad, text)
            self.assertIn("не посчитать", text)
            self.assertTrue(os.path.exists(os.path.join(path, "wip.txt")), action)
        self.assertIn("незакоммичено ?", p.listing(self.root)[0])

    def test_untracked_files_hidden_by_git_settings_still_count(self):
        path = self.task()
        sh(self.root, "config", "status.showUntrackedFiles", "no")
        with open(os.path.join(path, "new.txt"), "w") as f:
            f.write("not in git\n")
        self.assertEqual([e["dirty"] for e in p.entries(self.root)], [1])
        for action in ("merge", "drop", "pr"):
            text, bad = p.handle("parallel_finish", {"branch": "fix", "action": action, "project": self.root})
            self.assertTrue(bad, text)
            self.assertTrue(os.path.exists(os.path.join(path, "new.txt")), action)
        self.assertEqual(self.calls(), [])

    def test_untracked_files_in_the_main_folder_do_not_block_a_merge(self):
        self.task()
        with open(os.path.join(self.root, "note.txt"), "w") as f:
            f.write("mine\n")
        text, bad = p.finish("fix", "merge", self.root)
        self.assertFalse(bad, text)

    def test_merge_removes_a_branch_that_went_to_github_before_the_last_commit(self):
        path = self.task()
        text, bad = self.run_pr(merge=False)
        self.assertFalse(bad, text)
        self.commit(path, "later.txt", "later\n")
        text, bad = p.finish("fix", "merge", self.root)
        self.assertFalse(bad, text)
        self.assertIn("worktree и ветку убрал", text)
        self.assertEqual(sh(self.root, "branch", "--list", "parallel/fix"), "")
        self.assertTrue(os.path.isfile(os.path.join(self.root, "later.txt")))

    def test_what_git_refused_to_remove_is_reported(self):
        path = self.task()
        sh(self.root, "config", "branch.parallel/fix.mnrhTask", "fix it")
        sh(self.root, "worktree", "lock", path)
        for action, done in (("drop", "не полностью"), ("merge", "убрал не все")):
            text, bad = p.finish("fix", action, self.root, force=True)
            self.assertTrue(bad, text)
            self.assertIn(done, text)
            self.assertIn("locked", text)
            self.assertIn("ветка parallel/fix осталась", text)
            self.assertEqual([(e["base"], e["task"]) for e in p.entries(self.root)], [("main", "fix it")])
        self.assertTrue(os.path.isfile(os.path.join(self.root, "fix.txt")))
        self.commit(path, "more.txt", "more\n")
        text, bad = self.run_pr()
        self.assertIn("на Mac убрал не все", text)
        sh(self.root, "worktree", "unlock", path)
        text, bad = p.finish("fix", "drop", self.root, force=True)
        self.assertFalse(bad, text)
        self.assertEqual(p.entries(self.root), [])

    def test_commit_made_during_the_merge_keeps_the_branch(self):
        path = self.task()
        entry = p.entries(self.root)[0]
        left = p.forget_task(self.root, entry, "main")
        self.assertEqual(len(left), 1)
        self.assertIn("которых нет в main", left[0])
        self.assertFalse(os.path.exists(path))
        self.assertTrue(sh(self.root, "branch", "--list", "parallel/fix"))

    def test_unknown_action_deletes_nothing(self):
        path = self.task()
        for action in ("Drop", "", None):
            text, bad = p.handle("parallel_finish", {"branch": "fix", "action": action, "project": self.root})
            self.assertTrue(bad, text)
            self.assertTrue(os.path.exists(os.path.join(path, "fix.txt")), action)

    def test_tasks_are_found_when_the_projects_folder_is_a_symlink(self):
        self.task()
        link = os.path.join(self.tmp, "link")
        os.symlink(self.dev, link)
        os.environ["MNRH_PROJECTS"] = link
        self.assertEqual([(e["branch"], e["dirty"]) for e in p.entries(os.path.join(link, "demo"))], [("parallel/fix", 0)])

    def test_drop_empty_task_needs_no_force(self):
        path = os.path.join(p.worktree_root(self.root), "parallel-empty")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        sh(self.root, "worktree", "add", "-q", "-b", "parallel/empty", path, "HEAD")
        sh(self.root, "config", "branch.parallel/empty.mnrhBase", "main")
        text, bad = p.finish("empty", "drop", self.root)
        self.assertFalse(bad, text)
        self.assertFalse(os.path.exists(path))


class ParallelEnglish(ParallelFixture):
    """lang=en: что видит человек, без кириллицы."""

    def setUp(self):
        super().setUp()
        lang = patch("mnrhlib.lang", return_value="en")
        lang.start()
        self.addCleanup(lang.stop)

    def assertEnglish(self, text):
        self.assertIsNone(re.search("[А-Яа-яЁё]", text), text)

    def test_help(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), patch.object(sys, "argv", ["claude_parallel.py", "-h"]):
            p.main()
        self.assertEnglish(out.getvalue())
        self.assertIn("parallel drop <branch> [--force]", out.getvalue())

    def test_list(self):
        text, bad = p.handle("parallel_list", {"project": self.root})
        self.assertEqual((text, bad), ("No parallel tasks in demo.", False))
        self.task()
        text, bad = p.handle("parallel_list", {"project": self.root})
        self.assertFalse(bad, text)
        self.assertIn("parallel/fix: 1 commits on top of main, 0 uncommitted", text)
        self.assertEnglish(text)

    def test_drop_refusal(self):
        path = self.task()
        with open(os.path.join(path, "wip.txt"), "w") as f:
            f.write("wip\n")
        text, bad = p.finish("fix", "drop", self.root)
        self.assertTrue(bad)
        self.assertIn("parallel/fix has work in it: 1 uncommitted files", text)
        self.assertIn("repeat with --force", text)
        self.assertEnglish(text)

    def test_unknown_task(self):
        text, bad = p.finish("nope", "drop", self.root)
        self.assertTrue(bad)
        self.assertTrue(text.startswith('No parallel task "nope". '), text)
        self.assertEnglish(text)

    def test_refuses_dirty_worktree(self):
        path = self.task()
        with open(os.path.join(path, "fix.txt"), "a") as f:
            f.write("more\n")
        text, bad = self.run_pr()
        self.assertTrue(bad)
        self.assertEnglish(text)

    def test_failed_ci(self):
        self.task()
        self.put("checks.json", json.dumps([{"name": "build", "bucket": "fail", "link": "https://ci/1"}]))
        self.put("watch_rc", "1")
        text, bad = self.run_pr()
        self.assertTrue(bad)
        self.assertIn("CI on PR #7 failed, not merged.", text)
        self.assertEnglish(text)

    def test_passing_ci(self):
        self.task()
        self.put("checks.json", json.dumps([{"name": "build", "bucket": "pass", "link": ""}]))
        text, bad = self.run_pr()
        self.assertFalse(bad, text)
        self.assertEnglish(text)


class Start(unittest.TestCase):
    """start без окна: open_claude и поиск текущей сессии подменены."""

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.env = dict(os.environ)
        gitconf = os.path.join(self.tmp, "gitconfig")
        open(gitconf, "w").close()
        self.dev = os.path.join(self.tmp, "dev")
        self.root = os.path.join(self.dev, "demo")
        os.makedirs(self.root)
        os.environ.update({
            "GIT_CONFIG_GLOBAL": gitconf, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "MNRH_PROJECTS": self.dev})
        sh(self.root, "init", "-q", "-b", "main")
        self.write(".gitignore", ".env\n.env.*\nlocal.properties\nconfig/secrets.json\nnode_modules/\n")
        self.write("app.txt", "app\n")
        sh(self.root, "add", ".")
        sh(self.root, "commit", "-q", "-m", "init")
        import claude_open
        import claude_proc
        self.saved = claude_open.open_claude, claude_open.trusted, claude_proc.current_sid
        self.opened = []
        claude_open.open_claude = lambda args, cm: (self.opened.append(args) or ("Открыл окно.", False))
        claude_open.trusted = lambda path: True
        claude_proc.current_sid = lambda: self.sid
        self.sid = None

    def tearDown(self):
        import claude_open
        import claude_proc
        claude_open.open_claude, claude_open.trusted, claude_proc.current_sid = self.saved
        os.environ.clear()
        os.environ.update(self.env)
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write(self, rel, text="x\n"):
        path = os.path.join(self.root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def worktree(self):
        return p.entries(self.root)[0]["path"]

    def test_worktreeinclude_copies_only_ignored_matches(self):
        for rel in (".env", ".env.local", "config/secrets.json", "local.properties", "notes.txt",
                    "node_modules/x/a.js"):
            self.write(rel)
        self.write(".worktreeinclude", ".env\n.env.local\nconfig/secrets.json\nnotes.txt\napp.txt\n")
        text, bad = p.start("починить вход", self.root)
        self.assertFalse(bad, text)
        path = self.worktree()
        for rel in (".env", ".env.local", "config/secrets.json"):
            self.assertTrue(os.path.isfile(os.path.join(path, rel)), rel)
        # не игнорируется git (notes.txt) или не названо в .worktreeinclude (local.properties) — не копируется
        for rel in ("notes.txt", "local.properties", "node_modules/x/a.js"):
            self.assertFalse(os.path.exists(os.path.join(path, rel)), rel)
        self.assertIn("по .worktreeinclude", text)

    def test_without_worktreeinclude_the_old_list_is_copied(self):
        for rel in (".env", ".env.prod", "local.properties", "fastlane/.env", "config/secrets.json"):
            self.write(rel)
        text, bad = p.start("починить вход", self.root)
        self.assertFalse(bad, text)
        path = self.worktree()
        for rel in (".env", ".env.prod", "local.properties", "fastlane/.env"):
            self.assertTrue(os.path.isfile(os.path.join(path, rel)), rel)
        self.assertFalse(os.path.exists(os.path.join(path, "config/secrets.json")))
        self.assertIn("своего .worktreeinclude у проекта нет", text)

    def test_plain_start_does_not_resume(self):
        text, bad = p.start("починить вход", self.root, permission="auto")
        self.assertFalse(bad, text)
        args = self.opened[0]
        self.assertEqual(args["flags"], ["--permission-mode", "auto"])
        self.assertEqual(args["path"], self.worktree())
        self.assertIn("Задача: починить вход", args["prompt"])

    def test_fork_resumes_this_session_in_the_worktree(self):
        self.sid = "11111111-2222-3333-4444-555555555555"
        text, bad = p.handle("parallel_task", {"task": "починить вход", "project": self.root, "fork": True})
        self.assertFalse(bad, text)
        args = self.opened[0]
        self.assertEqual(args["flags"][:3], ["--resume", self.sid, "--fork-session"])
        self.assertEqual(args["path"], self.worktree())
        self.assertIn("форк", args["prompt"])
        self.assertIn(self.worktree(), args["prompt"])
        self.assertIn("форк сессии 11111111", text)

    def test_fork_outside_claude_creates_nothing(self):
        text, bad = p.start("починить вход", self.root, fork=True)
        self.assertTrue(bad)
        self.assertEqual(self.opened, [])
        self.assertEqual(p.entries(self.root), [])


class GithubRepo(unittest.TestCase):
    def test_urls(self):
        self.assertEqual(p.github_repo("https://github.com/acme/demo.git"), "acme/demo")
        self.assertEqual(p.github_repo("git@github.com:acme/demo.git"), "acme/demo")
        self.assertEqual(p.github_repo("ssh://git@github.com/acme/demo"), "acme/demo")
        self.assertEqual(p.github_repo("https://ghe.corp.example/acme/demo.git"), "ghe.corp.example/acme/demo")
        self.assertIsNone(p.github_repo("/tmp/origin.git"))
        self.assertIsNone(p.github_repo(""))


if __name__ == "__main__":
    unittest.main()

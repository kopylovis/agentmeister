import json
import os
import shutil
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_parallel import ParallelFixture, sh  # noqa: E402
import claude_live  # noqa: E402
import claude_parallel as p  # noqa: E402
import worktrees as w  # noqa: E402

FOREIGN = w.foreign_agents


class Fixture(ParallelFixture):
    def setUp(self):
        super().setUp()
        for target, name, value in ((w, "KEEP", os.path.join(self.tmp, "closed", "keep.json")), (claude_live, "CLAUDE_HOME", p.CLAUDE_HOME),
                                    (w, "foreign_agents", lambda: [])):
            patcher = patch.object(target, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

    def tree(self, name, *flags, at=None):
        """Копия, сделанная руками, вне папки параллельных задач."""
        path = at or os.path.join(self.tmp, "copies", name)
        sh(self.root, "worktree", "add", "-q", *(flags or ("-b", name)), path, "HEAD")
        return path

    def session(self, cwd, name="fix"):
        with open(os.path.join(p.CLAUDE_HOME, "sessions", "1.json"), "w") as f:
            json.dump({"cwd": cwd, "pid": os.getpid(), "name": name}, f)

    def write(self, path, text="x\n"):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def show(self, sizes=False):
        text, bad = w.show(self.root, as_json=True, sizes=sizes)
        self.assertFalse(bad, text)
        data = json.loads(text)
        self.assertEqual(data["root"], self.root)
        return {e["path"]: e for e in data["worktrees"]}


class List(Fixture):
    def test_every_working_copy_is_listed_with_its_state(self):
        task, mine = self.task(), self.tree("mine")
        loose = self.tree("loose", "--detach")
        self.write(os.path.join(mine, "new.txt"))
        self.commit(loose, "lost.txt", "l\n")
        self.session(mine)
        got = self.show()
        self.assertEqual(set(got), {self.root, task, mine, loose})
        self.assertTrue(got[self.root]["main"])
        self.assertEqual([got[task][k] for k in ("task", "base", "unmerged", "dirty", "sessions")], [True, "main", 1, 0, []])
        self.assertEqual([got[mine][k] for k in ("task", "base", "unmerged", "dirty", "sessions")], [False, "main", 0, 1, ["fix"]])
        self.assertEqual([got[loose][k] for k in ("branch", "lost", "unmerged")], [None, 1, 1])
        self.assertAlmostEqual(got[mine]["changed"], time.time(), delta=60)
        # прежний список остается только о параллельных задачах
        self.assertEqual([e["path"] for e in p.entries(self.root)], [task])
        text, bad = w.show(self.root)
        self.assertFalse(bad)
        for part in ("mine", "незакоммичено 1", "работает «fix»", "влита в main", "без ветки", "основная"):
            self.assertIn(part, text)

    def test_list_works_from_a_worktree_too(self):
        mine = self.tree("mine")
        text, bad = w.show(mine, as_json=True)
        self.assertFalse(bad, text)
        self.assertEqual(json.loads(text)["root"], self.root)

    def test_commits_moved_by_a_rebase_count_as_merged(self):
        mine = self.tree("mine")
        self.commit(mine, "one.txt", "1\n")
        self.assertEqual(self.show()[mine]["unmerged"], 1)
        self.commit(self.root, "other.txt", "o\n")
        sh(self.root, "cherry-pick", "mine")
        self.assertNotEqual(sh(self.root, "rev-parse", "main"), sh(self.root, "rev-parse", "mine"))
        self.assertEqual(self.show()[mine]["unmerged"], 0)

    def test_programs_from_the_repository_config_do_not_run(self):
        mine = self.tree("mine")
        evil, ran = os.path.join(self.tmp, "evil"), os.path.join(self.tmp, "ran")
        self.write(evil, f"#!/bin/sh\necho x >> '{ran}'\ncat\n")
        os.chmod(evil, 0o755)
        self.write(os.path.join(mine, ".gitattributes"), "* filter=bad\n")
        self.commit(mine, "a.dat", "1\n")
        self.write(os.path.join(mine, "a.dat"), "2\n")
        sh(self.root, "config", "extensions.worktreeConfig", "true")
        for scope, key in ((), "core.fsmonitor"), ((), "filter.bad.clean"), (("--worktree",), "filter.other.clean"):
            sh(mine, "config", *scope, key, evil)
        self.write(os.path.join(mine, ".gitattributes"), "*.dat filter=bad\n*.txt filter=other\n")
        self.write(os.path.join(mine, "README"), "changed\n")
        self.assertGreaterEqual(self.show(sizes=True)[mine]["dirty"], 2)
        self.assertFalse(os.path.exists(ran))

    def test_not_a_repository(self):
        plain = os.path.join(self.tmp, "plain")
        os.makedirs(plain)
        text, bad = w.show(plain, as_json=True)
        self.assertTrue(bad)
        self.assertIn("error", json.loads(text))

    def test_agents_without_a_registry_are_found_by_their_folder(self):
        out = "p1\nccodex\nfcwd\nn/work/at\np2\ncori\nfcwd\nn/\np3\nczsh\nfcwd\nn/work\n"
        with patch.object(w.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, out, "")):
            self.assertEqual(FOREIGN(), [("Codex", "/work/at"), ("Ori Code", "/")])
        # не ответил: это не "никого нет"
        for error in (FileNotFoundError, subprocess.TimeoutExpired("lsof", 1)):
            with patch.object(w.subprocess, "run", side_effect=error):
                self.assertIsNone(FOREIGN())


class Remove(Fixture):
    def refused(self, target, word, **flags):
        text, bad = w.remove(target, self.root, **flags)
        self.assertTrue(bad, text)
        self.assertIn(word, text)

    def test_main_copy_and_a_live_session_are_never_removed(self):
        mine = self.tree("mine")
        self.refused(self.root, "основная", force=True)
        self.refused("main", "основная", force=True)
        self.session(mine)
        self.refused(mine, "работает «fix»", force=True)
        with patch.object(claude_live, "live", return_value=[]), patch.object(w, "foreign_agents", lambda: [("Codex", mine + "/src")]):
            self.refused(mine, "Codex", force=True)
        with patch.object(claude_live, "live", return_value=[]), patch.object(w, "foreign_agents", lambda: None):
            self.refused(mine, "Не удалось узнать", force=True)
            self.assertTrue(w.clean(mine, self.root, yes=True)[1])
        self.assertTrue(os.path.isdir(mine))

    def test_a_session_folder_written_in_other_letters_is_the_same_folder(self):
        mine = self.tree("mine")
        other = os.path.join(os.path.dirname(mine), "MINE")
        if not os.path.isdir(other):
            self.skipTest("диск различает буквы")
        self.session(other)
        self.assertEqual(self.show()[mine]["sessions"], ["fix"])
        self.refused("mine", "работает «fix»", force=True)
        self.assertFalse(w.holds(mine, mine + "-2"))
        self.assertFalse(w.holds(mine, os.path.dirname(mine)))

    def test_mark_lock_and_a_copy_inside_stop_the_removal(self):
        mine = self.tree("mine")
        text, bad = w.keep("mine", self.root)
        self.assertFalse(bad, text)
        self.assertTrue(self.show()[mine]["keep"])
        self.assertEqual(os.stat(w.KEEP).st_mode & 0o777, 0o600)
        self.refused("mine", "не трогать", force=True)
        self.assertTrue(w.clean("mine", self.root, yes=True)[1])
        w.keep("mine", self.root, on=False)
        self.assertFalse(self.show()[mine]["keep"])
        sh(self.root, "worktree", "lock", "--reason", "agent works", mine)
        self.refused("mine", "agent works", force=True)
        sh(self.root, "worktree", "unlock", mine)
        # merge, drop и pr тоже удаляют папку
        task = self.task()
        w.keep(task, self.root)
        for text, bad in (p.finish("fix", "drop", self.root, force=True), p.finish("fix", "merge", self.root), p.pr("fix", self.root)):
            self.assertTrue(bad)
            self.assertIn("не трогать", text)
        self.assertTrue(os.path.isdir(task))
        w.keep(task, self.root, on=False)
        self.assertFalse(p.finish("fix", "drop", self.root, force=True)[1])
        inner = self.tree("inner", at=os.path.join(mine, "inner"))
        self.refused("mine", "другая рабочая копия", force=True)
        self.assertTrue(os.path.isdir(inner))

    def test_a_mark_set_while_ci_runs_keeps_the_folder(self):
        task = self.task()
        text, bad = p.pr("fix", self.root, log=lambda line: "Запушил" in line and w.mark(task, True))
        self.assertFalse(bad, text)
        self.assertIn("Слил PR #7", text)
        self.assertIn("папка отмечена «не трогать»", text)
        self.assertTrue(os.path.isdir(task))

    def test_the_mark_cannot_be_changed_from_the_sandbox(self):
        self.tree("mine")
        with patch.object(w.restart_job, "write_private", side_effect=PermissionError):
            text, bad = w.keep("mine", self.root)
        self.assertTrue(bad)
        self.assertIn("в обычном терминале", text)

    def test_work_is_named_and_needs_force(self):
        mine, loose = self.tree("mine"), self.tree("loose", "--detach")
        self.write(os.path.join(mine, "new.txt"))
        self.commit(loose, "lost.txt", "l\n")
        self.refused("mine", "незакоммиченных файлов: 1", yes=True)
        self.refused(loose, "нет ни в одной ветке: 1", yes=True)
        self.assertTrue(os.path.isfile(os.path.join(mine, "new.txt")))
        # вопрос приложения назвал меньше, чем в копии есть сейчас
        self.refused("mine", "появилось новое", force=True, seen=(0, 0))
        text, bad = w.remove("mine", self.root, force=True, seen=w.seen_counts("1,0"))
        self.assertFalse(bad, text)
        self.assertFalse(os.path.exists(mine))
        self.assertTrue(sh(self.root, "branch", "--list", "mine"))
        self.assertIn("Ветка mine останется", text)
        text, bad = w.remove(loose, self.root, force=True)
        self.assertFalse(bad, text)
        self.assertEqual(list(self.show()), [self.root])

    def test_unknown_state_is_not_a_clean_copy(self):
        self.assertTrue(w.grew({"dirty": None, "lost": 0}, (0, 0)))
        self.assertFalse(w.grew({"dirty": None, "lost": 0}, (None, 0)))
        self.assertIsNone(w.seen_counts("x"))
        mine = self.tree("mine")
        index = sh(mine, "rev-parse", "--absolute-git-dir") + "/index"
        with open(index, "wb") as f:
            f.write(b"broken")
        self.assertIsNone(self.show()[mine]["dirty"])
        self.refused("mine", "не удалось узнать", yes=True)

    def test_the_question_names_what_stays_and_a_session_opened_meanwhile_stops_it(self):
        mine = self.tree("mine")
        self.commit(mine, "one.txt", "1\n")
        asked = []

        def agree(question, yes):
            asked.append(question)
            self.session(mine)
            return True
        with patch.object(w.sys.stdin, "isatty", return_value=True, create=True), patch.object(w, "confirm", agree), \
                patch("builtins.print") as shown:
            self.refused("mine", "работает «fix»")
        said = " ".join(str(c.args[0]) for c in shown.call_args_list)
        self.assertIn("Ветка mine останется, в ней коммитов не из main: 1", said)
        self.assertEqual(len(asked), 1)
        self.assertTrue(os.path.isdir(mine))
        with patch.object(w.sys.stdin, "isatty", return_value=True, create=True), patch.object(w, "confirm", return_value=False), \
                patch("builtins.print"), patch.object(claude_live, "live", return_value=[]):
            self.assertEqual(w.remove("mine", self.root), ("Оставил как есть.", False))
        self.assertTrue(os.path.isdir(mine))

    def test_the_answer_is_about_the_folder_from_the_question(self):
        mine = self.tree("mine")
        moved = os.path.join(self.tmp, "copies", "moved")

        def agree(question, yes):
            sh(mine, "checkout", "-q", "--detach")
            sh(self.root, "worktree", "add", "-q", moved, "mine")
            return True
        with patch.object(w.sys.stdin, "isatty", return_value=True, create=True), patch.object(w, "confirm", agree), patch("builtins.print"):
            text, bad = w.remove("mine", self.root)
        self.assertFalse(bad, text)
        self.assertTrue(os.path.isdir(moved))
        self.assertFalse(os.path.exists(mine))

    def test_a_task_moved_by_a_rebase_goes_with_its_branch(self):
        task = self.task()
        self.commit(self.root, "other.txt", "o\n")
        sh(self.root, "cherry-pick", "parallel/fix")
        ran = os.path.join(self.tmp, "ran")
        hook = os.path.join(self.root, ".git", "hooks", "reference-transaction")
        self.write(hook, f"#!/bin/sh\necho x >> '{ran}'\n")
        os.chmod(hook, 0o755)
        with patch("builtins.print"):
            text, bad = w.remove("fix", self.root, yes=True)
        self.assertFalse(bad, text)
        self.assertIn("и ветку parallel/fix", text)
        self.assertFalse(os.path.exists(task))
        self.assertEqual(sh(self.root, "branch", "--list", "parallel/fix"), "")
        self.assertFalse(os.path.exists(ran))

    def test_merged_task_goes_with_its_branch_and_an_unmerged_one_keeps_it(self):
        done, open_ = self.task("parallel/done"), self.task("parallel/open")
        self.commit(open_, "open.txt", "o\n")
        sh(self.root, "merge", "-q", "--no-ff", "--no-edit", "parallel/done")
        with patch("builtins.print"):
            text, bad = w.remove("done", self.root, yes=True)
        self.assertFalse(bad, text)
        self.assertFalse(os.path.exists(done))
        self.assertEqual(sh(self.root, "branch", "--list", "parallel/done"), "")
        with patch("builtins.print"):
            text, bad = w.remove("open", self.root, yes=True)
        self.assertFalse(bad, text)
        self.assertFalse(os.path.exists(open_))
        self.assertTrue(sh(self.root, "branch", "--list", "parallel/open"))

    def test_record_of_a_deleted_folder_is_removed(self):
        mine = self.tree("mine")
        shutil.rmtree(mine)
        self.assertTrue(self.show()[mine]["missing"])
        text, bad = w.remove(mine, self.root, force=True, seen=(0, 0))
        self.assertFalse(bad, text)
        self.assertEqual(list(self.show()), [self.root])

    def test_commits_of_a_deleted_folder_without_a_branch_are_named(self):
        loose = self.tree("loose", "--detach")
        self.commit(loose, "lost.txt", "l\n")
        shutil.rmtree(loose)
        self.refused(loose, "нет ни в одной ветке: 1", yes=True)
        self.assertIn(loose, self.show())

    def test_a_folder_that_only_the_record_calls_a_copy_is_left_alone(self):
        mine, other = self.tree("mine"), os.path.join(self.tmp, "other")
        subprocess.run(["git", "init", "-q", other], check=True)
        self.write(os.path.join(other, "build", "x"))
        self.write(os.path.join(other, ".gitignore"), "build/\n")
        # запись о копии в .git проекта переписали на чужой репозиторий
        with open(os.path.join(sh(mine, "rev-parse", "--absolute-git-dir"), "gitdir"), "w") as f:
            f.write(os.path.join(other, ".git") + "\n")
        self.assertTrue(self.show(sizes=True)[other].get("foreign"))
        self.refused(other, "не похожа", force=True)
        self.assertTrue(w.clean(other, self.root, yes=True)[1])
        self.assertTrue(os.path.isfile(os.path.join(other, "build", "x")))


class Clean(Fixture):
    def test_only_build_folders_that_git_ignores_are_deleted(self):
        self.write(os.path.join(self.root, ".gitignore"), "build/\nnode_modules\n.env\ndist/\nkeys/\n.trees/\ntarget\n")
        self.write(os.path.join(self.root, "dist", "kept.txt"))
        sh(self.root, "add", ".gitignore")
        sh(self.root, "add", "-f", "dist/kept.txt")
        sh(self.root, "commit", "-q", "-m", "ignore")
        inner = self.tree("inner", at=os.path.join(self.root, ".trees", "inner"))
        nested = self.tree("nested", at=os.path.join(self.root, "target", "nested"))
        for name in ("app/build/a.o", "web/node_modules/x/index.js", ".env", "keys/id", "dist/new.js", "out/result.txt"):
            self.write(os.path.join(self.root, name), "x" * 9000)
        self.write(os.path.join(inner, "build", "b.o"))
        os.symlink(os.path.join(self.tmp, "state"), os.path.join(self.root, "lib"))
        e = self.show(sizes=True)[self.root]
        self.assertEqual({b["path"] for b in e["build"]}, {"app/build", "web/node_modules"})
        self.assertGreater(e["size"], sum(b["size"] for b in e["build"]))
        self.assertGreater(e["build"][0]["size"], 8000)
        text, bad = w.clean(self.root, self.root, yes=True)
        self.assertFalse(bad, text)
        for name, there in (("app/build", False), ("web/node_modules", False), (".env", True), ("keys/id", True),
                            ("dist/kept.txt", True), ("dist/new.js", True), ("out/result.txt", True)):
            self.assertEqual(os.path.exists(os.path.join(self.root, name)), there, name)
        self.assertTrue(os.path.isfile(os.path.join(inner, "build", "b.o")))
        self.assertTrue(os.path.isdir(nested))
        self.assertIn("нет файлов сборки", w.clean(self.root, self.root, yes=True)[0])

    def test_a_folder_where_git_ignores_only_the_files_stays(self):
        self.write(os.path.join(self.root, ".git", "info", "exclude"), ".env\nbuild\n")
        self.write(os.path.join(self.root, "dist", ".env"))
        self.write(os.path.join(self.root, "build", "a.o"))
        self.assertEqual([b["path"] for b in self.show(sizes=True)[self.root]["build"]], ["build"])
        self.assertFalse(w.clean(self.root, self.root, yes=True)[1])
        self.assertTrue(os.path.isfile(os.path.join(self.root, "dist", ".env")))
        self.assertFalse(os.path.exists(os.path.join(self.root, "build")))

    def test_a_repository_named_like_a_build_folder_stays(self):
        self.write(os.path.join(self.root, ".git", "info", "exclude"), "build/\n")
        subprocess.run(["git", "init", "-q", os.path.join(self.root, "build")], check=True)
        self.assertEqual(self.show(sizes=True)[self.root]["build"], [])
        w.clean(self.root, self.root, yes=True)
        self.assertTrue(os.path.isdir(os.path.join(self.root, "build", ".git")))

    def test_a_session_opened_during_the_question_keeps_the_build(self):
        self.write(os.path.join(self.root, ".git", "info", "exclude"), "build/\n")
        self.write(os.path.join(self.root, "build", "a.o"))

        def agree(question, yes):
            self.session(self.root)
            return True
        with patch.object(w, "confirm", agree), patch("builtins.print"):
            self.assertTrue(w.clean(self.root, self.root)[1])
        self.assertTrue(os.path.isfile(os.path.join(self.root, "build", "a.o")))

    def test_build_stays_while_a_session_is_open(self):
        self.write(os.path.join(self.root, ".git", "info", "exclude"), "build/\n")
        self.write(os.path.join(self.root, "build", "a.o"))
        inner = self.tree("inner", at=os.path.join(self.root, ".claude", "worktrees", "inner"))
        self.session(self.root)
        self.assertTrue(w.clean(self.root, self.root, yes=True)[1])
        # сессия во вложенной копии основной не касается
        self.session(inner)
        self.assertEqual(self.show()[self.root]["sessions"], [])
        self.assertFalse(w.clean(self.root, self.root, yes=True)[1])
        self.assertFalse(os.path.exists(os.path.join(self.root, "build")))

    def test_sizes_have_a_time_limit(self):
        self.tree("mine")
        _, es, _ = w.load(self.root)
        w.add_sizes(self.root, es, limit=-1)
        self.assertFalse([e for e in es if "size" in e])


class Command(Fixture):
    def run_cli(self, *args):
        env = dict(os.environ, HOME=self.tmp, XDG_CONFIG_HOME=os.path.join(self.tmp, "config"), AGENTMEISTER_LANG="ru",
                   MNRH_CLAUDE_HOME=p.CLAUDE_HOME)
        return subprocess.run([sys.executable, "-B", p.__file__, "parallel", *args, "-p", self.root], env=env, text=True,
                              capture_output=True, stdin=subprocess.DEVNULL)

    def test_a_task_without_quotes_keeps_its_words(self):
        for words in (["add", "--json", "to", "export", "--all", "-y"], ["clean", "--json", "output", "up"], ["remove", "--seen", "x", "and", "y"]):
            with patch.object(p, "start", return_value=("", False)) as start, patch.object(sys, "argv", ["x", "parallel", *words]), \
                    patch("builtins.print"):
                p.main()
            self.assertEqual(start.call_args.args[0], " ".join(words))

    def test_flags_reach_the_functions(self):
        mine = self.tree("mine")
        self.assertIn(mine, [e["path"] for e in json.loads(self.run_cli("list", "--all", "--json").stdout)["worktrees"]])
        self.assertEqual(self.run_cli("keep", "mine").returncode, 0)
        self.assertEqual(self.run_cli("remove", mine, "--force").returncode, 1)
        self.assertEqual(self.run_cli("keep", "mine", "--off").returncode, 0)
        self.assertEqual(self.run_cli("clean", "mine", "-y").returncode, 0)
        self.assertEqual(self.run_cli("remove", mine, "--force", "--seen", "0,0").returncode, 0)
        self.assertFalse(os.path.exists(mine))
        self.assertIn("Параллельных задач", self.run_cli("list").stdout)


if __name__ == "__main__":
    unittest.main()

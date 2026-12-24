import contextlib
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from unittest.mock import patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import mnrh_todo  # noqa: E402
import mnrhlib  # noqa: E402
from mnrhlib import write_json  # noqa: E402


class WriteJson(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cm-json-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.path = os.path.join(self.dir, "a.json")

    def test_writes_and_replaces(self):
        write_json(self.path, {"a": "б"}, ensure_ascii=False)
        with open(self.path, encoding="utf-8") as f:
            self.assertEqual(f.read(), '{"a": "б"}')
        write_json(self.path, {"a": 1}, newline=True, indent=2)
        with open(self.path) as f:
            self.assertEqual(f.read(), '{\n  "a": 1\n}\n')
        self.assertEqual(os.listdir(self.dir), ["a.json"])

    def test_half_of_an_emoji_does_not_lose_the_file(self):
        write_json(self.path, {"title": "a\ud83d", "b": "в"}, ensure_ascii=False)
        with open(self.path, encoding="utf-8") as f:
            self.assertEqual(json.load(f), {"title": "a?", "b": "в"})

    def test_private_mode(self):
        write_json(self.path, {}, mode=0o600)
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)

    def test_failure_keeps_old_file_and_no_temp(self):
        write_json(self.path, {"ok": True})
        with self.assertRaises(TypeError):
            write_json(self.path, {"bad": object()})
        with open(self.path) as f:
            self.assertEqual(json.load(f), {"ok": True})
        self.assertEqual(os.listdir(self.dir), ["a.json"])


LIB = os.path.dirname(os.path.abspath(mnrhlib.__file__))


def at_once(code, count):
    """Запустить count процессов с этим кодом сразу (номер процесса в sys.argv[1]) и дождаться всех."""
    procs = [subprocess.Popen([sys.executable, "-c", f"import sys; sys.path.insert(0, {LIB!r})\n" + code, str(i)])
             for i in range(count)]
    return [p.wait() for p in procs]


class WriteConfig(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cm-config-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.path = os.path.join(self.dir, "config")
        stack = patch.object(mnrhlib, "CONFIG", self.path)
        stack.start()
        self.addCleanup(stack.stop)

    def read(self):
        with open(self.path, encoding="utf-8") as f:
            return f.read()

    def test_changes_only_its_keys(self):
        with open(self.path, "w", encoding="utf-8") as f:
            f.write("# мои настройки\nlang=ru\n\nprojects=/a:/b\nlang=en\nbrief=on\n")
        os.chmod(self.path, 0o600)
        mnrhlib.write_config(lang="ru", brief=None, guard="on")
        self.assertEqual(self.read(), "# мои настройки\nlang=ru\n\nprojects=/a:/b\nguard=on\n")
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)
        self.assertEqual(sorted(os.listdir(self.dir)), [".config.lock", "config"])

    def test_keeps_a_symlink_to_dotfiles(self):
        real = os.path.join(self.dir, "dotfiles")
        os.symlink(real, self.path)
        mnrhlib.write_config(lang="ru")
        self.assertTrue(os.path.islink(self.path))
        with open(real) as f:
            self.assertEqual(f.read(), "lang=ru\n")

    def test_parallel_writes_keep_every_key(self):
        codes = at_once(f"import mnrhlib; mnrhlib.CONFIG = {self.path!r}\n"
                        "for n in range(10): mnrhlib.write_config(**{f'k{sys.argv[1]}_{n}': '1'})", 6)
        self.assertEqual(codes, [0] * 6)
        self.assertEqual(len(mnrhlib.read_config()), 60)


class Backlog(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="cm-todo-")
        self.addCleanup(shutil.rmtree, self.dir, True)
        stack = patch.object(mnrh_todo, "TODO_DIR", self.dir)
        stack.start()
        self.addCleanup(stack.stop)

    def test_keeps_lines_written_by_hand(self):
        mnrh_todo.add("/x/app", "первая")
        path = os.path.join(self.dir, "app.md")
        with open(path, "a", encoding="utf-8") as f:
            f.write("\n## Потом\n  подробности\n- без даты\n")
        mnrh_todo.add("/x/app", "вторая")
        self.assertFalse(mnrh_todo.done("/x/app", "1")[1])
        self.assertFalse(mnrh_todo.remove("/x/app", "вторая")[1])
        with open(path, encoding="utf-8") as f:
            text = f.read()
        self.assertIn("\n## Потом\n  подробности\n- без даты\n", text)
        self.assertNotIn("вторая", text)
        self.assertEqual([(it["text"], it["done"]) for it in mnrh_todo.load("/x/app")], [("первая", True)])

    def test_whole_text_beats_a_part_of_another_task(self):
        for text in ("тесты для proxy", "тесты"):
            mnrh_todo.add("/x/app", text)
        self.assertFalse(mnrh_todo.done("/x/app", "тесты")[1])
        self.assertEqual([it["text"] for it in mnrh_todo.open_items("/x/app")], ["тесты для proxy"])

    def test_done_and_rm_without_a_number_ask_for_it(self):
        def cli(*args):
            out = io.StringIO()
            with contextlib.redirect_stdout(out), patch.object(mnrh_todo, "root_for", return_value=("/x/app", None)):
                return mnrh_todo.cli(list(args)), out.getvalue()

        cli("первая")
        for word in ("done", "rm"):
            for args in ([word], [word, " "]):
                code, text = cli(*args)
                self.assertEqual(code, 1)
                self.assertIn("1. первая", text)
                self.assertIn(f"agentmeister todo {word} <N>", text)
        self.assertEqual([it["text"] for it in mnrh_todo.open_items("/x/app")], ["первая"])
        self.assertEqual(cli("add", "done")[0], 0)
        self.assertEqual(cli("done", "2")[0], 0)
        self.assertEqual([it["text"] for it in mnrh_todo.open_items("/x/app")], ["первая"])

    def test_start_opens_a_session_with_the_task(self):
        import claude_open
        for text in ("тесты для proxy", "тесты"):
            mnrh_todo.add("/x/app", text)
        out = io.StringIO()
        with contextlib.redirect_stdout(out), patch.object(mnrh_todo, "root_for", return_value=("/x/app", None)), \
                patch.object(claude_open, "open_claude", return_value=("Открыл вкладку", False)) as opened, \
                patch.object(claude_open, "trusted", return_value=True) as trusted:
            # целый текст сильнее номера и куска, как у done
            for ref, text in ((["1"], "тесты для proxy"), (["тесты"], "тесты"), (["для", "proxy"], "тесты для proxy")):
                self.assertEqual(mnrh_todo.cli(["start", *ref]), 0)
                self.assertEqual(opened.call_args.args[0], {"path": "/x/app", "prompt": text, "todo": text})
            self.assertIn("Открыл вкладку", out.getvalue())
            opened.reset_mock()
            for ref in ([], ["7"], ["нет такой"]):
                self.assertEqual(mnrh_todo.cli(["start", *ref]), 1)
            opened.assert_not_called()
            opened.return_value = ("не открылась", True)
            self.assertEqual(mnrh_todo.cli(["start", "1"]), 1)
            # папке еще не доверяют: совет для человека, а не про параметры инструмента
            trusted.return_value = False
            opened.reset_mock()
            self.assertEqual(mnrh_todo.cli(["start", "1"]), 1)
            opened.assert_not_called()
            self.assertIn("повтори команду", out.getvalue())
        # начатая задача остается открытой, новых не появляется
        self.assertEqual([it["text"] for it in mnrh_todo.open_items("/x/app")], ["тесты для proxy", "тесты"])

    def test_same_folder_name_means_another_backlog(self):
        base = tempfile.mkdtemp(prefix="cm-todo-projects-")
        self.addCleanup(shutil.rmtree, base, True)
        work, home, moved = (os.path.join(base, d, "app") for d in ("work", "home", "moved"))
        for d in (work, home):
            os.makedirs(d)
        mnrh_todo.add(work, "рабочая")
        mnrh_todo.add(home, "домашняя")
        self.assertEqual([it["text"] for it in mnrh_todo.open_items(work)], ["рабочая"])
        self.assertEqual([it["text"] for it in mnrh_todo.open_items(home)], ["домашняя"])
        self.assertIn(f"app ({home})", mnrh_todo.everything()[0])
        # worktree с тем же именем папки смотрит в бэклог своего репозитория
        tree = os.path.join(base, "trees", "app")
        os.makedirs(tree)
        with open(os.path.join(tree, ".git"), "w", encoding="utf-8") as f:
            f.write(f"gitdir: {work}/.git/worktrees/app\n")
        self.assertEqual([it["text"] for it in mnrh_todo.open_items(tree)], ["рабочая"])
        # папку перенесли: задачи остаются, а заголовок узнает новое место
        os.makedirs(os.path.dirname(moved))
        os.rename(work, moved)
        mnrh_todo.add(moved, "вторая")
        self.assertEqual([it["text"] for it in mnrh_todo.open_items(moved)], ["рабочая", "вторая"])
        self.assertEqual(mnrh_todo.owner_of(mnrh_todo.path_of(moved)), ("app", moved))

    def test_parallel_adds_lose_nothing(self):
        codes = at_once(f"import mnrh_todo; mnrh_todo.TODO_DIR = {self.dir!r}\n"
                        "for n in range(10): mnrh_todo.add('/x/app', f'task {sys.argv[1]}-{n}')", 6)
        self.assertEqual(codes, [0] * 6)
        self.assertEqual(len(mnrh_todo.load("/x/app")), 60)


class Log(unittest.TestCase):
    def test_long_log_keeps_the_last_half(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "x.log")
            with patch.object(mnrhlib, "LOG_LIMIT", 2000):
                mnrhlib.add_log(path, "первая")
                os.chmod(path, 0o600)
                for n in range(200):
                    mnrhlib.add_log(path, f"строка {n} \ud800")  # половина эмодзи журнал не роняет
                    self.assertLessEqual(os.path.getsize(path), 2100)
            with open(path, encoding="utf-8") as f:
                lines = f.read().splitlines()
            self.assertIn("строка 199", lines[-1])
            for line in lines:  # обрезка идет по границе строк
                self.assertRegex(line, r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d строка \d+ ")
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            self.assertEqual(os.listdir(tmp), ["x.log"])

    def test_missing_folder_is_not_an_error(self):
        mnrhlib.add_log("/nonexistent/x.log", "text")


if __name__ == "__main__":
    unittest.main()

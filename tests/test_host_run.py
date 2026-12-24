import io
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import claude_open
import proxy
import host_run
import host_runs


def setUpModule():
    # тексты проверяются на русском, язык машины не важен; английский проверяет отдельный тест
    patcher = patch("mnrhlib.lang", return_value="ru")
    patcher.start()
    unittest.addModuleCleanup(patcher.stop)
    # настоящий журнал показывает, что выполнялось вне песочницы: проверкам там не место
    logs = tempfile.TemporaryDirectory()
    unittest.addModuleCleanup(logs.cleanup)
    log = patch.object(host_run, "LOG", os.path.join(logs.name, "host-run.log"))
    log.start()
    unittest.addModuleCleanup(log.stop)
    runs = patch.object(host_runs, "RUNS", os.path.join(logs.name, "runs"))
    runs.start()
    unittest.addModuleCleanup(runs.stop)


def tearDownModule():
    pass  # без этой функции Python 3.9 не выполняет addModuleCleanup, и подмена языка достается следующим тестам


def write_commands(path, commands):
    Path(path).write_text(json.dumps({"commands": commands}))


class Rules(unittest.TestCase):
    def test_load_and_resolve(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "commands.json"
            write_commands(path, {
                "ios": {"cwd": "~/x", "run": ["bundle", "exec", "fastlane", "ios_beta"]},
                "fire": {"cwd": tmp, "run": ["fastlane", "upload"], "args": True},
            })
            rules = host_run.load(path)
            self.assertEqual(rules["ios"]["cwd"], os.path.expanduser("~/x"))
            self.assertEqual(host_run.resolve("fire", ["notes:hi"], rules), (["fastlane", "upload", "notes:hi"], tmp))
            self.assertEqual(host_run.resolve("ios", [], rules)[0], ["bundle", "exec", "fastlane", "ios_beta"])
            with self.assertRaises(host_run.RuleError):
                host_run.resolve("ios", ["--evil"], rules)
            with self.assertRaises(host_run.RuleError):
                host_run.resolve("rm", [], rules)

    def test_bad_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "commands.json"
            self.assertEqual(host_run.load(path), {})
            for commands in ({"list": {"cwd": tmp, "run": ["x"]}}, {"a": {"cwd": tmp, "run": "x"}},
                             {"a": {"cwd": "rel", "run": ["x"]}}, {"a": {"run": ["x"]}}):
                with self.subTest(commands=commands):
                    write_commands(path, commands)
                    with self.assertRaises(host_run.RuleError):
                        host_run.load(path)
            path.write_text("{")
            with self.assertRaises(host_run.RuleError):
                host_run.load(path)

    def test_env_drops_proxy(self):
        env = host_run.command_env({"HTTPS_PROXY": "http://127.0.0.1:1", "all_proxy": "x", "MNRH_PROXY": "1",
                                    "PATH": "/bin"})
        self.assertEqual(env, {"PATH": "/bin"})
        env = host_run.command_env({"TZ": "Asia/Almaty", "MNRH_PROXY_TZ": "Asia/Almaty", "PATH": "/bin"})
        self.assertEqual(env, {"PATH": "/bin"})
        env = host_run.command_env({"TZ": "Europe/Paris", "PATH": "/bin"})
        self.assertEqual(env, {"TZ": "Europe/Paris", "PATH": "/bin"})
        env = host_run.command_env({"LANG": "de_DE.UTF-8", "LC_ALL": "de_DE.UTF-8", "MNRH_PROXY_LOCALE": "de_DE.UTF-8",
                                    "MNRH_PROXY_LANG_WAS": "ru_RU.UTF-8", "PATH": "/bin"})
        self.assertEqual(env, {"LANG": "ru_RU.UTF-8", "PATH": "/bin"})


class TrustedRead(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/tmp")  # /tmp — системная ссылка root, ее можно
        self.addCleanup(self.tmp.cleanup)
        self.conf = Path(self.tmp.name) / "conf"
        self.conf.mkdir()
        self.path = self.conf / "commands.json"
        write_commands(self.path, {"t": {"cwd": self.tmp.name, "run": ["true"]}})
        self.path.chmod(0o600)

    def test_reads_a_private_file(self):
        self.assertIn("t", host_run.load(self.path))

    def test_refuses_a_symlinked_parent(self):
        link = Path(self.tmp.name) / "link"
        link.symlink_to(self.conf)
        with self.assertRaisesRegex(host_run.RuleError, "ссылка"):
            host_run.load(link / "commands.json")

    def test_refuses_a_symlinked_file(self):
        link = self.conf / "other.json"
        link.symlink_to(self.path)
        with self.assertRaises(host_run.RuleError):
            host_run.load(link)

    def test_refuses_writable_by_others(self):
        self.path.chmod(0o620)
        with self.assertRaisesRegex(host_run.RuleError, "chmod 600"):
            host_run.load(self.path)
        self.path.chmod(0o600)
        self.conf.chmod(0o777)
        try:
            with self.assertRaisesRegex(host_run.RuleError, "другие"):
                host_run.load(self.path)
        finally:
            self.conf.chmod(0o700)

    def test_missing_file_is_an_empty_list(self):
        self.assertEqual(host_run.load(self.conf / "none.json"), {})
        self.assertEqual(host_run.load(Path(self.tmp.name) / "none" / "commands.json"), {})


class Roundtrip(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.sock = str(Path(self.tmp.name) / "s")
        self.commands = str(Path(self.tmp.name) / "commands.json")
        write_commands(self.commands, {
            "echo": {"cwd": self.tmp.name, "run": [sys.executable, "-c",
                                                   "import os, sys; print(os.getcwd(), *sys.argv[1:]); "
                                                   "print(os.environ.get('HTTPS_PROXY')); sys.exit(3)"],
                     "args": True},
            "fixed": {"cwd": self.tmp.name, "run": ["true"]},
            "sleep": {"cwd": self.tmp.name, "run": [sys.executable, "-c",
                                                    f"import time, pathlib; pathlib.Path({self.tmp.name!r}, 'started').touch(); "
                                                    "time.sleep(30)"]},
        })
        self.server = host_run.Server(self.sock, self.commands)
        listener = host_run.listen(self.sock)
        self.addCleanup(listener.close)
        threading.Thread(target=self.server.serve_forever, args=(listener,), daemon=True).start()

    def tearDown(self):
        self.tmp.cleanup()

    def call(self, name, args):
        out, err = io.BytesIO(), io.StringIO()
        with patch.dict(os.environ, HTTPS_PROXY="http://127.0.0.1:9"):
            code = host_run.call(name, args, self.sock, out, err)
        return code, out.getvalue().decode(), err.getvalue()

    def test_background_child_does_not_hold_the_answer(self):
        """Команда вышла, а ее фоновый процесс держит вывод: код возврата приходит сразу, и процесс живет дальше."""
        mark = Path(self.tmp.name, "late")
        write_commands(self.commands, {"bg": {"cwd": self.tmp.name, "run": [
            "/bin/sh", "-c", f"(sleep 3; echo late; echo done > '{mark}') & echo now; exit 4"]}})
        began = time.monotonic()
        code, out, _ = self.call("bg", [])
        self.assertEqual((code, out), (4, "now\n"))
        self.assertLess(time.monotonic() - began, 2.5)
        deadline = time.time() + 10
        while not mark.exists() and time.time() < deadline:
            time.sleep(0.1)
        self.assertTrue(mark.exists())

    def test_runs_with_output_and_code(self):
        code, out, _ = self.call("echo", ["a b", "c"])
        self.assertEqual(code, 3)
        self.assertEqual(out.splitlines(), [f"{os.path.realpath(self.tmp.name)} a b c", "None"])

    def test_refuses_unknown_and_extra_args(self):
        for name, args in (("rm", []), ("fixed", ["-rf"])):
            with self.subTest(name=name):
                code, out, err = self.call(name, args)
                self.assertEqual((code, out), (2, ""))
                self.assertIn("agentmeister host-run:", err)

    def test_ping(self):
        info = host_run.ping(self.sock)
        self.assertEqual(info["pid"], os.getpid())
        self.assertEqual(info["jobs"], 0)
        self.assertEqual(info["code"], host_run.CODE)
        self.assertEqual(info["ops"], ["add", "remove", "open", "app", "cancel"])

    def last(self, name):
        """Запись последнего запуска, когда исполнитель ее закончил: код выхода клиент видит чуть раньше."""
        for _ in range(100):
            meta = next((m for m in host_runs.read() if m["name"] == name), None)
            if meta and meta["end"]:
                return meta
            time.sleep(0.05)
        self.fail(f"{name}: нет законченной записи")

    def test_run_is_kept_with_its_output(self):
        tab = "0F1E2D3C-4B5A-4978-8695-A4B3C2D1E0F9"
        with patch.dict(os.environ, AGENTMEISTER_TAB=tab):
            _, out, _ = self.call("echo", ["a b"])
        meta = self.last("echo")
        self.assertEqual((meta["code"], meta["tab"], meta["stopped"], meta["lost"]), (3, tab.lower(), False, False))
        self.assertEqual(meta["run"][-1], "a b")
        log = Path(host_runs.RUNS, meta["id"] + ".log")
        self.assertEqual(log.read_text(), out)
        # вывод может нести секреты: папка и файлы только этого пользователя
        self.assertEqual(os.stat(host_runs.RUNS).st_mode & 0o777, 0o700)
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)

    def test_command_that_did_not_start_is_kept_too(self):
        write_commands(self.commands, {"gone": {"cwd": self.tmp.name, "run": ["/no/such/program"]}})
        self.assertEqual(self.call("gone", [])[0], 127)
        meta = self.last("gone")
        self.assertEqual(meta["code"], 127)
        self.assertIn("/no/such/program", Path(host_runs.RUNS, meta["id"] + ".log").read_text())

    def test_full_disk_does_not_stop_the_command(self):
        with patch.object(host_runs, "RUNS", os.path.join(self.commands, "runs")):  # папка внутри файла не создастся
            code, out, _ = self.call("echo", ["x"])
        self.assertEqual((code, len(out.splitlines())), (3, 2))

    def test_only_a_person_stops_a_running_command(self):
        done = []
        thread = threading.Thread(target=lambda: done.append(self.call("sleep", [])))
        thread.start()
        for _ in range(100):
            if self.server.running:
                break
            time.sleep(0.05)
        out, err = io.BytesIO(), io.StringIO()
        with patch.object(host_run, "sandboxed", return_value=True):
            self.assertEqual(host_run.send_op({"op": "cancel", "run": "sleep"}, self.sock, out, err), 2)
        self.assertEqual(len(self.server.running), 1)
        with patch.object(host_run, "sandboxed", return_value=False):
            self.assertEqual(host_run.send_op({"op": "cancel", "run": "fixed"}, self.sock, out, err), 1)
            self.assertEqual(host_run.send_op({"op": "cancel", "run": "sleep"}, self.sock, out, err), 0)
        thread.join(10)
        self.assertEqual(done[0][0], 128 + signal.SIGTERM)
        meta = self.last("sleep")
        self.assertTrue(meta["stopped"])
        for _ in range(100):  # запись закончена чуть раньше, чем исполнитель забывает команду
            if not self.server.running:
                break
            time.sleep(0.05)
        self.assertEqual(self.server.running, {})

    def test_stop_right_after_the_start(self):
        def log(text):
            if text.startswith("start "):
                for _, halt in list(self.server.running.values()):
                    halt()
        with patch.object(host_run, "log", side_effect=log):
            code, _, _ = self.call("sleep", [])
        self.assertEqual(code, 128 + signal.SIGTERM)
        self.assertTrue(self.last("sleep")["stopped"])

    def test_client_gone_stops_command(self):
        conn = socket.socket(socket.AF_UNIX)
        conn.connect(self.sock)
        conn.sendall(b'{"name": "sleep", "args": []}\n')
        started = Path(self.tmp.name) / "started"
        for _ in range(100):
            if started.exists() and self.server.jobs == 1:
                break
            time.sleep(0.05)
        self.assertEqual(self.server.jobs, 1)
        conn.close()
        for _ in range(100):
            if self.server.jobs == 0:
                break
            time.sleep(0.05)
        self.assertEqual(self.server.jobs, 0)

    def test_no_server(self):
        err = io.StringIO()
        self.assertEqual(host_run.call("echo", [], str(Path(self.tmp.name) / "none"), io.BytesIO(), err), 125)
        self.assertIn("не запущен", err.getvalue())


class EditList(unittest.TestCase):
    """add и remove: окно подменено, проверяется, что и когда пишется в список."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.sock = str(self.dir / "s")
        self.commands = self.dir / "conf" / "commands.json"
        self.commands.parent.mkdir()
        self.project = self.dir / "project"
        self.project.mkdir()
        self.commands.write_text(json.dumps({"commands": {
            "keep": {"cwd": str(self.project), "run": ["make", "test"], "note": "чужое поле остается"},
            "fire": {"cwd": str(self.project), "run": ["fastlane", "upload"], "args": True},
        }}, indent=4))
        self.commands.chmod(0o600)
        listener = host_run.listen(self.sock)
        self.addCleanup(listener.close)
        threading.Thread(target=host_run.Server(self.sock, str(self.commands)).serve_forever, args=(listener,),
                         daemon=True).start()
        self.answer = "allow"
        self.asked = []

        def ask(conn, change):
            self.asked.append(change)
            return self.answer

        patcher = patch.object(host_run, "ask_human", side_effect=ask)
        patcher.start()
        self.addCleanup(patcher.stop)

    def edit(self, op, argv):
        out, err = io.BytesIO(), io.StringIO()
        request = host_run.parse_add(argv) if op == "add" else host_run.parse_remove(argv)
        code = host_run.send_op(request, self.sock, out, err)
        return code, out.getvalue().decode(), err.getvalue()

    def rules(self):
        return json.loads(self.commands.read_text())["commands"]

    def test_add_keeps_the_other_entries(self):
        before = self.rules()
        code, out, _ = self.edit("add", ["hello", "--cwd", str(self.project), "--run", "echo", "hello world"])
        self.assertEqual(code, 0)
        self.assertIn("hello добавлена", out)
        rules = self.rules()
        self.assertEqual(rules["hello"], {"cwd": host_run.tilde(str(self.project)), "run": ["echo", "hello world"]})
        self.assertEqual({k: v for k, v in rules.items() if k != "hello"}, before)
        self.assertEqual(list(rules), ["keep", "fire", "hello"])
        self.assertEqual(self.commands.stat().st_mode & 0o777, 0o600)
        self.assertIn("hello", host_run.load(self.commands))
        self.assertEqual(len(self.asked), 1)
        with patch("mnrhlib.lang", return_value="ru"):
            args = host_run.dialog_args(self.asked[0])
        shown = dict(zip(args[::2], args[1::2]))
        self.assertEqual(shown["--title"], "agentmeister host-run: добавить команду")
        self.assertEqual(shown["--heading"], "Сессия просит новую команду для host-run")
        self.assertEqual(shown["--code"], '"hello": {\n  "cwd": %s,\n  "run": ["echo", "hello world"]\n}'
                         % json.dumps(host_run.tilde(str(self.project))))
        self.assertNotIn("аргументы", shown["--text"])
        self.assertEqual((shown["--allow"], shown["--deny"]), ("Разрешить", "Отказать"))
        self.assertIn("{left}", shown["--expiry"])
        self.assertEqual(shown["--timeout"], str(host_run.CONFIRM_TIMEOUT))
        self.assertEqual([p.name for p in self.commands.parent.iterdir()], ["commands.json"])

    def test_add_creates_the_list(self):
        self.commands.unlink()
        self.commands.parent.rmdir()
        code, _, _ = self.edit("add", ["one", "--args", "--cwd", str(self.project), "--run", "true"])
        self.assertEqual(code, 0)
        self.assertEqual(self.rules(), {"one": {"cwd": host_run.tilde(str(self.project)), "run": ["true"],
                                                "args": True}})
        self.assertEqual(self.commands.parent.stat().st_mode & 0o777, 0o700)

    def test_refusal_leaves_the_file(self):
        before = self.commands.read_bytes()
        for answer, reason in (("deny", "отказ"), ("closed", "закрыли"), ("timeout", "нет ответа")):
            with self.subTest(answer=answer):
                self.answer = answer
                code, out, err = self.edit("add", ["hello", "--cwd", str(self.project), "--run", "true"])
                self.assertEqual((code, out), (1, ""))
                self.assertIn("hello не добавлена", err)
                self.assertIn(reason, err)
                self.assertEqual(self.commands.read_bytes(), before)

    def test_existing_name_needs_replace(self):
        before = self.commands.read_bytes()
        code, _, err = self.edit("add", ["keep", "--cwd", str(self.project), "--run", "make", "lint"])
        self.assertEqual(code, 2)
        self.assertIn("--replace", err)
        self.assertEqual(self.asked, [])
        self.assertEqual(self.commands.read_bytes(), before)

        code, out, _ = self.edit("add", ["keep", "--cwd", str(self.project), "--run", "make", "lint", "--replace"])
        self.assertEqual(code, 0)
        self.assertIn("заменена", out)
        with patch("mnrhlib.lang", return_value="ru"):
            code = dict(zip(*[iter(host_run.dialog_args(self.asked[0]))] * 2))["--code"]
        now, becomes = code.split("// станет")
        self.assertIn("// сейчас", now)
        self.assertIn('["make", "test"]', now)
        self.assertIn('"note": "чужое поле остается"', now)
        self.assertIn('["make", "lint"]', becomes)
        self.assertEqual(self.rules()["keep"]["run"], ["make", "lint"])
        self.assertEqual(list(self.rules()), ["keep", "fire"])

    def test_dialog_follows_the_language(self):
        self.edit("add", ["one", "--args", "--cwd", str(self.project), "--run", "true"])
        self.edit("remove", ["fire"])
        add, remove = self.asked
        with patch("mnrhlib.lang", return_value="en"):
            shown = dict(zip(*[iter(host_run.dialog_args(add))] * 2))
            gone = dict(zip(*[iter(host_run.dialog_args(remove))] * 2))
        self.assertEqual(shown["--heading"], "A session wants a new host-run command")
        self.assertTrue(shown["--text"].startswith("The command runs outside the sandbox with direct network access. "
                                                   "Once allowed, any proxied session can run it."))
        self.assertIn("append their own arguments", shown["--text"])
        self.assertIn('"args": true', shown["--code"])
        self.assertEqual((shown["--allow"], shown["--deny"]), ("Allow", "Deny"))
        self.assertEqual(shown["--expiry"], "No answer in {left} counts as deny")
        self.assertIn("{app}", shown["--covered"])
        self.assertIn("mouse or trackpad", shown["--note"])
        for ready in (True, False):
            with patch("remote_approve.phone_ready", return_value=ready):
                self.assertEqual("с телефона" in host_run.dialog(add)["note"], ready)
        self.assertIn("allowlist", shown["--context"])
        self.assertEqual(gone["--title"], "agentmeister host-run: remove a command")
        self.assertIn("fire", gone["--heading"])
        self.assertIn('["fastlane", "upload"]', gone["--code"])

    def test_same_entry_needs_no_window(self):
        self.commands.write_text(json.dumps({"commands": {
            "same": {"cwd": host_run.tilde(str(self.project)), "run": ["true"]}}}))
        code, out, _ = self.edit("add", ["same", "--cwd", str(self.project), "--run", "true"])
        self.assertEqual((code, self.asked), (0, []))
        self.assertIn("том же виде", out)

    def test_remove(self):
        code, out, _ = self.edit("remove", ["fire"])
        self.assertEqual(code, 0)
        self.assertIn("удалена", out)
        self.assertEqual(list(self.rules()), ["keep"])
        self.assertEqual(self.rules()["keep"]["note"], "чужое поле остается")
        code, _, err = self.edit("remove", ["fire"])
        self.assertEqual(code, 2)
        self.assertIn("нет в списке", err)

    def test_refused_remove_keeps_the_entry(self):
        self.answer = "deny"
        code, _, err = self.edit("remove", ["fire"])
        self.assertEqual(code, 1)
        self.assertIn("fire не удалена", err)
        self.assertIn("fire", self.rules())

    def test_bad_requests(self):
        cases = (["list", "--cwd", str(self.project), "--run", "x"],
                 ["bad name", "--cwd", str(self.project), "--run", "x"],
                 ["x", "--cwd", str(self.dir / "none"), "--run", "x"])
        for argv in cases:
            with self.subTest(argv=argv):
                code, _, _ = self.edit("add", argv)
                self.assertEqual(code, 2)
        self.assertEqual(self.asked, [])

    def test_list_changed_while_the_window_was_open(self):
        def ask(conn, change):
            self.commands.write_text(json.dumps({"commands": {}}))
            return "allow"

        with patch.object(host_run, "ask_human", side_effect=ask):
            code, _, err = self.edit("add", ["hello", "--cwd", str(self.project), "--run", "true"])
        self.assertEqual(code, 2)
        self.assertIn("поменялся", err)
        self.assertEqual(self.rules(), {})

    def test_old_runner_is_not_asked(self):
        err = io.StringIO()
        with patch.object(host_run, "ping", return_value={"version": "1.17.0", "pid": 1, "jobs": 0}):
            code = host_run.send_op(host_run.parse_remove(["fire"]), self.sock, io.BytesIO(), err)
        self.assertEqual(code, 125)
        self.assertIn("не умеет remove", err.getvalue())
        self.assertIn("fire", self.rules())

    def test_parse_add(self):
        with patch("os.getcwd", return_value="/work"):
            request = host_run.parse_add(["n", "--cwd", "sub", "--run", "a", "--flag", "b", "--args", "--replace"])
        self.assertEqual(request, {"op": "add", "replace": True,
                                   "command": {"name": "n", "cwd": "/work/sub", "run": ["a", "--flag", "b"],
                                               "args": True}})
        for argv in ([], ["--cwd", "x"], ["n", "--run", "x"], ["n", "--cwd", "/x"], ["n", "--bogus"]):
            with self.subTest(argv=argv), self.assertRaises(host_run.RuleError):
                host_run.parse_add(argv)


class OpenTab(unittest.TestCase):
    """host-run open: исполнитель получает первый запрос целиком и открывает вкладку сам."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(self.tmp.cleanup)
        self.sock = str(Path(self.tmp.name) / "s")
        listener = host_run.listen(self.sock)
        self.addCleanup(listener.close)
        threading.Thread(target=host_run.Server(self.sock, str(Path(self.tmp.name) / "none")).serve_forever,
                         args=(listener,), daemon=True).start()

    def open(self, argv, result=("Открыл новую вкладку iTerm2", False), strict=False):
        out, err = io.BytesIO(), io.StringIO()
        client = {"proxy": True, "strict": strict, "flags": ["--dangerously-skip-permissions"]}, False
        with patch.object(claude_open, "open_tab", return_value=result) as tab, \
                patch.object(host_run, "client_launch", return_value=client):
            code = host_run.send_op({"op": "open", "argv": argv}, self.sock, out, err)
        return code, out.getvalue().decode(), err.getvalue(), tab

    def test_prompt_reaches_the_runner_whole(self):
        prompt = 'строка 1\nстрока "2" с \'кавычками\'\n\t$HOME `date` \\ конец'
        code, out, _, tab = self.open(["tossling", "--", "--remote-control", "tossling", prompt])
        self.assertEqual(code, 0)
        self.assertIn("Открыл", out)
        cmd = tab.call_args.args[0]
        self.assertEqual(cmd[1:], ["open", "tossling", "-k", "-x", "--new", "--", "--remote-control", "tossling",
                                   prompt])

    def test_strict_session_gets_a_strict_tab_even_if_it_kept_quiet(self):
        code, _, _, tab = self.open(["tossling"], strict=True)
        self.assertEqual(code, 0)
        self.assertIn("--strict", tab.call_args.args[0])

    def test_loosening_flag_is_refused(self):
        code, _, err, tab = self.open(["tossling", "--", "--dangerously-skip-permissions"])
        self.assertEqual(code, 2)
        self.assertIn("--dangerously-skip-permissions", err)
        tab.assert_not_called()

    def test_direct_is_refused(self):
        code, _, err, tab = self.open(["tossling", "-d", "--", "hi"])
        self.assertEqual(code, 2)
        self.assertIn("-d", err)
        tab.assert_not_called()

    def test_failure_is_reported(self):
        code, out, err, _ = self.open(["tossling"], ("iTerm2 не открыл вкладку (нет окна).", True))
        self.assertEqual((code, out), (1, ""))
        self.assertIn("не открыл", err)


class AppTab(unittest.TestCase):
    """Вкладка в приложении по просьбе сессии: кто просит, говорит исполнитель, а не сама сессия."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(self.tmp.cleanup)
        self.sock = str(Path(self.tmp.name) / "s")
        self.folder = os.path.join(self.tmp.name, "state", "app-open")
        listener = host_run.listen(self.sock)
        self.addCleanup(listener.close)
        threading.Thread(target=host_run.Server(self.sock, str(Path(self.tmp.name) / "none")).serve_forever,
                         args=(listener,), daemon=True).start()

    def app(self, answer, seen):
        for _ in range(200):
            names = [n for n in os.listdir(self.folder) if n.endswith(".json") and not n.endswith(".reply.json")] \
                if os.path.isdir(self.folder) else []
            if names:
                path = os.path.join(self.folder, names[0])
                seen.append(json.loads(Path(path).read_text()))
                os.remove(path)
                Path(path[:-5] + ".reply.json").write_text(json.dumps(answer))
                return
            time.sleep(0.02)

    def ask(self, request, client, answer={"ok": True, "tab": "x"}, sandboxed=True, path=None):  # noqa: B006
        seen = []
        app = threading.Thread(target=self.app, args=(answer, seen), daemon=True)
        if answer is not None:
            app.start()
        with patch.object(host_run, "STATE", os.path.dirname(self.folder)), patch.object(host_run, "APP_OPEN", self.folder), \
                patch.object(host_run, "sandboxed", return_value=sandboxed), \
                patch.object(host_run, "client_launch", return_value=client), patch.object(claude_open, "APP_WAIT", 0.5):
            result = host_run.ask_app(request, 0, path or self.sock)
        if answer is not None and seen:
            app.join()
        return result, seen

    def test_the_runner_says_who_asks(self):
        lie = {"path": "/tmp/p", "from": "someone else", "asker": {"pid": 1, "strict": False}}
        for client, strict in ((({"proxy": True, "strict": True, "flags": []}, False), True),
                               (({"proxy": True, "strict": False, "flags": []}, False), False),
                               ((None, False), True)):  # отвязалась от родителей: чья она, не видно
            with self.subTest(client=client):
                result, seen = self.ask(lie, client)
                self.assertEqual(result, (True, {"ok": True, "tab": "x"}))
                self.assertEqual(seen[0]["asker"], {"pid": os.getpid(), "strict": strict})
                self.assertEqual((seen[0]["path"], seen[0]["from"]), ("/tmp/p", "someone else"))
        self.assertEqual(os.stat(self.folder).st_mode & 0o777, 0o700)

    def test_refusal_and_silence_of_the_app(self):
        self.assertEqual(self.ask({}, (None, False), {"ok": False, "error": "no"})[0], (True, {"ok": False, "error": "no"}))
        # приложение закрыто: вкладку откроет терминал, второй раз файлом не просим
        self.assertEqual(self.ask({}, (None, False), None)[0], (True, None))
        self.assertEqual(os.listdir(self.folder), [])

    def test_a_new_version_does_not_stop_the_runner_mid_question(self):
        asking = threading.Thread(target=self.ask, args=({}, (None, False), None), daemon=True)
        asking.start()
        seen = set()
        while asking.is_alive():
            seen.add(host_run.ping(self.sock)["jobs"])
            time.sleep(0.02)
        self.assertIn(1, seen)
        self.assertEqual(host_run.ping(self.sock)["jobs"], 0)

    def test_a_session_without_the_sandbox_needs_no_runner(self):
        result, seen = self.ask({"path": "/tmp/p"}, (None, True), sandboxed=False, path="/tmp/no-such-socket")
        self.assertEqual(result, (True, {"ok": True, "tab": "x"}))
        self.assertEqual(seen[0]["asker"], {"pid": os.getpid(), "strict": False})

    def test_without_the_runner_the_old_way_is_left(self):
        self.assertEqual(self.ask({}, (None, False), None, path="/tmp/no-such-socket")[0], (False, None))
        # исполнитель прежней версии просьбы не знает
        with patch.object(host_run.Server, "app", lambda self, conn, request: (
                host_run.send_frame(conn, b"e", b"name and args are required"), host_run.send_frame(conn, b"x", b"2"))):
            self.assertEqual(self.ask({}, (None, False), None)[0], (False, None))


class Restart(unittest.TestCase):
    def test_old_runner_keeps_a_newer_socket(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            path = str(Path(tmp) / "s")
            old = host_run.listen(path)
            mine = os.stat(path).st_ino
            new = host_run.listen(path)  # новый исполнитель занял путь своим сокетом
            self.addCleanup(old.close)
            self.addCleanup(new.close)
            host_run.remove_own_socket(path, mine)
            self.assertTrue(os.path.exists(path))
            host_run.remove_own_socket(path, os.stat(path).st_ino)
            self.assertFalse(os.path.exists(path))

    def test_waits_for_the_old_runner_to_exit(self):
        child = subprocess.Popen([sys.executable, "-c", "import signal, sys, time\n"
                                  "signal.signal(signal.SIGTERM, lambda *_: (time.sleep(0.5), sys.exit(0)))\n"
                                  "print('ready', flush=True)\ntime.sleep(30)"], stdout=subprocess.PIPE)
        self.assertEqual(child.stdout.readline(), b"ready\n")
        child.stdout.close()
        threading.Thread(target=child.wait, daemon=True).start()  # как launchd: выход виден сразу
        start = time.monotonic()
        with patch.object(host_run, "log"):
            host_run.stop_old(child.pid)
        self.assertGreaterEqual(time.monotonic() - start, 0.4)
        with self.assertRaises(ProcessLookupError):
            os.kill(child.pid, 0)

    def test_lock_waits_for_the_old_holder(self):
        import fcntl
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "pid"
            held = open(path, "a+")
            fcntl.flock(held, fcntl.LOCK_EX)
            with open(path, "a+") as f:
                self.assertFalse(host_run.lock(f, wait=0.2))
                threading.Timer(0.2, held.close).start()
                self.assertTrue(host_run.lock(f, wait=2))


class English(unittest.TestCase):
    def test_messages_follow_the_language(self):
        with patch("mnrhlib.lang", return_value="en"):
            with self.assertRaisesRegex(host_run.RuleError, "no command 'nope'"):
                host_run.resolve("nope", [], {})
            self.assertIn("<name>", host_run.usage())
            self.assertIn("isn't running", host_run.not_running())
            self.assertEqual(host_run.answer_text("deny"), "denied in the window")
            self.assertNotRegex(host_run.usage() + host_run.add_usage(), "[а-яА-Я]")


class EntryText(unittest.TestCase):
    def test_non_latin_characters_are_named(self):
        found = host_run.foreign_chars({"x": {"cwd": "~/Developer/t\u043essling", "run": ["echo", "a\u00a0b"]}})
        self.assertEqual(found, ["\u043e U+043E CYRILLIC SMALL LETTER O", "  U+00A0 NO-BREAK SPACE"])

    def test_lone_surrogate_is_refused_before_the_window(self):
        with tempfile.TemporaryDirectory() as tmp:
            request = {"op": "add", "command": {"name": "x", "cwd": tmp, "run": ["echo", "\ud800"]}}
            with self.assertRaises(host_run.RuleError):
                host_run.plan_change(request, os.path.join(tmp, "commands.json"))


class PinnedConfirm(unittest.TestCase):
    def test_window_is_built_from_the_source_read_at_start(self):
        import hashlib
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "main.swift"
            src.write_bytes(b"// honest window\n")
            out = Path(tmp) / "confirm"
            out.mkdir()
            digest = hashlib.sha256(b"// honest window\n").hexdigest()[:16]
            built = out / f"agentmeister-confirm-{digest}"
            built.write_text("#!/bin/sh\n")
            built.chmod(0o755)
            with patch.object(host_run, "CONFIRM_SRC", str(src)), patch.object(host_run, "CONFIRM_DIR", str(out)), \
                    patch.object(host_run, "PINNED_CONFIRM", None):
                host_run.pin_confirm()
                src.write_bytes(b"// window that answers allow by itself\n")  # сессия переписала исходник
                self.assertEqual(host_run.confirm_helper(), str(built))

    def test_code_hash_covers_the_window_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "main.swift"
            src.write_bytes(b"a")
            with patch.object(host_run, "CONFIRM_SRC", str(src)):
                first = host_run.code_hash()
                src.write_bytes(b"b")
                self.assertNotEqual(first, host_run.code_hash())


class CoveredConfirm(unittest.TestCase):
    """Окно другой программы поверх окна подтверждения: функции берутся из main.swift, само окно не показывается."""

    HARNESS = """
func window(_ pid: Int, _ name: String, alpha: Double = 1, x: Double = 0) -> [String: Any] {
    [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowOwnerName as String: name,
     kCGWindowAlpha as String: NSNumber(value: alpha), kCGWindowLayer as String: NSNumber(value: 2147483628),
     kCGWindowBounds as String: CGRect(x: x, y: 0, width: 100, height: 100).dictionaryRepresentation]
}
let paths: [pid_t: String] = [
    1: "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer",
    2: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock", 3: "/Users/me/WindowServer", 4: "/tmp/Dock"]
let ours = CGRect(x: 50, y: 50, width: 100, height: 100)
func check(_ windows: [[String: Any]]) { print(covering(windows, ours) { paths[$0] ?? "" } ?? "-") }
check([])
check([window(1, "Window Server"), window(2, "Dock"), window(Int(getpid()), "agentmeister")])
check([window(5, "Clear", alpha: 0), window(5, "Beside", x: 500)])
check([window(2, "Dock"), window(5, "Dimmer", alpha: 0.01)])
check([window(3, "Window Server")])
check([window(4, "Dock")])
check([window(5, "a\\u{202E}b\\nc")])
check([window(5, String(repeating: "x", count: 90))])
check([window(5, "")])
check([[kCGWindowOwnerPID as String: NSNumber(value: 5), kCGWindowOwnerName as String: "No frame"]])
print(programPath(getpid()).hasSuffix("/covered"))
"""

    @unittest.skipUnless(shutil.which("swiftc"), "requires swiftc")
    def test_a_window_on_top_is_found_by_its_program(self):
        source = Path(host_run.CONFIRM_SRC).read_text(encoding="utf-8")
        cut = ["import AppKit"]
        for name in ("visible", "covering", "programPath"):
            start = source.index(f"func {name}(")
            cut.append(source[start:source.index("\n}\n", start) + 3])
        with tempfile.TemporaryDirectory() as tmp:
            main, binary = Path(tmp) / "main.swift", os.path.join(tmp, "covered")
            main.write_text("\n".join(cut) + self.HARNESS, encoding="utf-8")
            built = subprocess.run(["swiftc", "-swift-version", "5", "-o", binary, str(main)], capture_output=True, text=True)
            self.assertEqual(built.returncode, 0, built.stderr)
            out = subprocess.run([binary], capture_output=True, text=True, timeout=30).stdout.splitlines()
        self.assertEqual(out, ["-", "-", "-", "Dimmer", "Window Server", "Dock", "a\\u202Eb c", "x" * 40 + "…", "pid 5",
                               "No frame", "true"])

    def test_the_button_checks_before_and_after_the_press(self):
        source = Path(host_run.CONFIRM_SRC).read_text(encoding="utf-8")
        press = source[source.index("override func mouseDown"):source.index("final class Arming")]
        self.assertEqual(press.count("!isCovered()"), 2)
        self.assertIn("arming.checkCover()", source)
        self.assertNotIn("window.level = .floating", source)


class Profile(unittest.TestCase):
    def test_claude_profile_protects_the_list(self):
        command = proxy.session_command(17890, ["true"], claude=True)
        self.assertIn(f"HOST_RUN_CONF={os.path.realpath(host_run.CONF_DIR)}", command)
        self.assertIn(f"HOST_RUN_STATE={os.path.realpath(host_run.STATE)}", command)
        self.assertIn(f"HOST_RUN_PID={os.path.realpath(host_run.PIDFILE)}", command)
        profile = command[command.index("-p") + 1]
        self.assertIn('(deny file-write* file-link (subpath (param "HOST_RUN_CONF"))', profile)
        self.assertIn('(deny file-read* (literal (param "HOST_RUN_PID")))', profile)
        # в выводе прошлых запусков бывают секреты: закрыт во всех профилях
        for command in (command, proxy.session_command(17890, ["true"])):
            self.assertIn(f"HOST_RUN_RUNS={os.path.realpath(host_runs.RUNS)}", command)
            self.assertIn('(deny file-read* (subpath (param "HOST_RUN_RUNS")))', command[command.index("-p") + 1])

    def test_claude_profile_protects_parents(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = os.path.realpath(tmp)
            with patch.multiple(host_run, CONF_DIR=f"{real}/a/b/host-run", STATE=f"{real}/s/host-run"):
                command = proxy.session_command(17890, ["true"], claude=True)
                parents = host_run.protected_parents()
        params = {a.split("=", 1)[1] for a in command if a.startswith("HOST_RUN_UP")}
        for path in (f"{real}/a/b", f"{real}/a", real, f"{real}/s", os.path.dirname(real)):
            self.assertIn(path, params)
        self.assertNotIn("/", params)
        self.assertEqual(len(params), len(parents))
        profile = command[command.index("-p") + 1]
        self.assertIn(f'(literal (param "HOST_RUN_UP{len(parents) - 1}"))', profile)
        self.assertNotIn(f'HOST_RUN_UP{len(parents)}"', profile)

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_sandboxed_session_reaches_socket_but_cannot_write(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            conf, state = Path(tmp) / "up" / "conf", Path(tmp) / "state"
            conf.mkdir(parents=True)
            state.mkdir()
            sock = str(state / "s")
            listener = host_run.listen(sock)
            self.addCleanup(listener.close)
            write_commands(conf / "commands.json", {"t": {"cwd": tmp, "run": ["true"]}})
            (state / "host-run.pid").write_text("1")
            (state / "runs").mkdir()
            (state / "runs" / "1.log").write_text("token")
            threading.Thread(target=host_run.Server(sock, str(conf / "commands.json")).serve_forever,
                             args=(listener,), daemon=True).start()
            client = f"""\
import sys
sys.path.insert(0, {str(Path(host_run.__file__).parent)!r})
import host_run
for path in ({str(conf / 'commands.json')!r}, {str(state / 'x')!r}):
    try:
        open(path, 'w')
    except PermissionError:
        pass
    else:
        sys.exit('wrote ' + path)
import os
attempts = {{
    'rename a parent of the list': lambda: os.rename({str(Path(tmp) / 'up')!r}, {str(Path(tmp) / 'moved')!r}),
    'link the list': lambda: os.link({str(conf / 'commands.json')!r}, {str(Path(tmp) / 'list-link')!r}),
    'open the pid file': lambda: open({str(state / 'host-run.pid')!r}),
    'read the output of a run': lambda: open({str(state / 'runs' / '1.log')!r}),
    'list the runs': lambda: os.listdir({str(state / 'runs')!r}),
}}
for name, action in attempts.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit('could ' + name)
open({str(Path(tmp) / 'other')!r}, 'w').close()  # рядом писать можно
sys.exit(host_run.call('t', [], {sock!r}))
"""
            with patch.multiple(host_run, CONF_DIR=str(conf), STATE=str(state), PIDFILE=str(state / "host-run.pid")), \
                    patch.object(host_runs, "RUNS", str(state / "runs")):
                command = proxy.session_command(17890, [sys.executable, "-c", client], claude=True)
            subprocess.run(command, check=True, timeout=10)


class Runs(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        runs = patch.object(host_runs, "RUNS", os.path.join(self.dir.name, "runs"))
        runs.start()
        self.addCleanup(runs.stop)

    def run_of(self, name, ago=0, code=0, text=b"ok\n", **meta):
        """Готовый запуск, который кончился ago секунд назад."""
        record = host_runs.Record(name, ["make", name], self.dir.name, 1)
        record.add(text)
        record.end(code)
        at = time.time() - ago
        host_runs.remove(record.id)
        run_id = f"{int(at * 1000):013d}-{record.id[14:]}"
        host_runs.save(dict(record.meta, id=run_id, start=at - 5, end=at, **meta))
        Path(host_runs.RUNS, run_id + ".log").write_bytes(text)
        return run_id

    def cli(self, *args):
        out, err = io.TextIOWrapper(io.BytesIO(), encoding="utf-8"), io.StringIO()
        with patch("sys.stdout", out), patch("sys.stderr", err), patch.object(host_run, "load", return_value={}):
            code = host_run.main(["log", *args])
        out.flush()
        return code, out.buffer.getvalue().decode(), err.getvalue()

    def test_old_and_extra_runs_go_away(self):
        old = self.run_of("build", ago=host_runs.KEEP_SECONDS + 60)
        many = [self.run_of("test", ago=100 - i) for i in range(host_runs.KEEP_PER_COMMAND + 2)]
        going = host_runs.Record("build", ["make"], self.dir.name, 1)
        Path(host_runs.RUNS, "notes.txt").touch()
        lonely = f"{int((time.time() - 7200) * 1000):013d}-00000000"
        Path(host_runs.RUNS, lonely + ".log").touch()
        host_runs.sweep()
        self.assertEqual({m["id"] for m in host_runs.read()}, {going.id, *many[2:]})
        self.assertEqual(sorted(os.listdir(host_runs.RUNS)),
                         sorted([f"{i}{end}" for i in [going.id, *many[2:]] for end in (".json", ".log")] + ["notes.txt"]))
        self.assertNotIn(old + ".log", os.listdir(host_runs.RUNS))
        going.end(0)

    def test_long_output_keeps_its_end(self):
        with patch.object(host_runs, "KEEP_BYTES", 1000):
            record = host_runs.Record("build", ["make"], self.dir.name, 1)
            for i in range(1000):
                record.add(f"line {i}\n".encode())
            record.end(0)
        text = Path(host_runs.RUNS, record.id + ".log").read_text()
        self.assertLessEqual(len(text), 1000)
        self.assertRegex(text, r"\Aline \d+\n")
        self.assertTrue(text.endswith("line 999\n"))
        self.assertTrue(host_runs.read()[0]["cut"])

    def test_run_of_a_dead_runner_is_not_going(self):
        record = host_runs.Record("build", ["make"], self.dir.name, 1)
        self.assertTrue(host_runs.running(host_runs.read()[0]))
        host_runs.save(dict(record.meta, runner=99999999))
        self.assertFalse(host_runs.running(host_runs.read()[0]))
        host_runs.save(record.meta)
        host_runs.adopt()  # новый исполнитель: за чужой запуск он не отвечает
        meta = host_runs.read()[0]
        self.assertTrue(meta["lost"] and meta["end"])
        self.assertIn("прервана", self.cli()[1])

    def test_log_lists_runs_and_prints_the_last_one(self):
        self.assertEqual(self.cli()[0], 0)
        self.run_of("build", ago=60, text=b"old\n")
        self.run_of("build", ago=30, code=65, text=b"new\n", session=True)
        self.run_of("deploy", ago=10)
        code, out, _ = self.cli()
        self.assertEqual(code, 0)
        rows = out.splitlines()
        self.assertEqual([row.split()[1] for row in rows[:3]], ["deploy", "build", "build"])
        self.assertIn("код 65", rows[1])
        self.assertIn("из сессии", rows[1])
        code, out, err = self.cli("build")
        # вывод отдельно от заголовка: его отдают в grep и в файл
        self.assertEqual((code, out), (0, "new\n"))
        self.assertIn("make build", err)
        self.assertEqual(self.cli("nope")[:2], (1, ""))

    def test_session_cannot_see_the_log(self):
        with patch.object(host_runs.os, "listdir", side_effect=PermissionError(1, "Operation not permitted")):
            code, out, err = self.cli()
        self.assertEqual((code, out), (1, ""))
        self.assertIn("секреты", err)

    def test_older_list_with_its_own_log_command_still_runs_it(self):
        rule = {"log": {"cwd": self.dir.name, "run": ["true"], "args": False}}
        with patch.object(host_run, "load", return_value=rule), patch.object(host_run, "call", return_value=0) as call:
            self.assertEqual(host_run.main(["log"]), 0)
        call.assert_called_once_with("log", [])
        with self.assertRaises(host_run.RuleError):
            host_run.plan_change({"op": "add", "command": {"name": "log", "cwd": self.dir.name, "run": ["true"]}},
                                 os.path.join(self.dir.name, "commands.json"))


class ServeForever(unittest.TestCase):
    def test_closing_the_listener_stops_the_loop_quietly(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            listener = host_run.listen(str(Path(tmp) / "s"))
            errors = []

            def serve():
                try:
                    host_run.Server(str(Path(tmp) / "s"), str(Path(tmp) / "none")).serve_forever(listener)
                except BaseException as e:  # noqa: BLE001
                    errors.append(e)

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            time.sleep(0.1)
            listener.close()
            thread.join(3)
            self.assertFalse(thread.is_alive())
            self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()


class FreshHome(unittest.TestCase):
    """Новый пользователь: ни ~/.config/mnrh, ни ~/.config/agentmeister еще нет, host-run берет папки agentmeister."""

    BIN = str(Path(host_run.__file__).resolve().parents[3] / "bin" / "agentmeister")

    def setUp(self):
        self.home = tempfile.mkdtemp(dir="/tmp", prefix="hr-")  # короткий путь: у сокета предел длины
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("XDG_", "MNRH_", "AGENTMEISTER_")) and k.lower() not in
                    ("https_proxy", "http_proxy", "all_proxy", "no_proxy")}
        self.env.update(HOME=self.home, PYTHONDONTWRITEBYTECODE="1")

    def tearDown(self):
        subprocess.run([self.BIN, "host-run", "stop"], env=self.env, capture_output=True, timeout=20)
        import shutil
        shutil.rmtree(self.home, True)

    def cli(self, *args, timeout=30):
        return subprocess.run([self.BIN, "host-run", *args], env=self.env, capture_output=True, text=True,
                              timeout=timeout, stdin=subprocess.DEVNULL)

    def test_default_paths_and_sandbox_rules(self):
        code = (f"import sys; sys.path.insert(0, {str(Path(host_run.__file__).parent)!r}); import host_run; "
                "print(host_run.CONF_DIR); print(host_run.STATE); print(' '.join(host_run.sandbox_params()))")
        out = subprocess.run([sys.executable, "-c", code], env=self.env, capture_output=True, text=True,
                             check=True).stdout.splitlines()
        home = os.path.realpath(self.home)
        self.assertEqual(out[0], f"{self.home}/.config/agentmeister/host-run")
        self.assertEqual(out[1], f"{self.home}/.local/state/agentmeister/host-run")
        self.assertIn(f"HOST_RUN_CONF={home}/.config/agentmeister/host-run", out[2])
        self.assertIn(f"HOST_RUN_STATE={home}/.local/state/agentmeister/host-run", out[2])
        self.assertNotIn("mnrh", out[2])

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires running outside a sandbox")
    def test_runner_serves_a_new_user(self):
        conf = Path(self.home, ".config", "agentmeister", "host-run")
        conf.mkdir(parents=True)
        work = Path(self.home, "work")
        work.mkdir()
        write_commands(conf / "commands.json", {"hello": {"cwd": str(work), "run": ["/bin/echo", "hi from host-run"]}})
        (conf / "commands.json").chmod(0o600)
        runner = subprocess.Popen([self.BIN, "host-run", "serve"], env=self.env, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        self.addCleanup(lambda: runner.poll() is None and runner.kill())
        sock = Path(self.home, ".local", "state", "agentmeister", "host-run", "host-run.sock")
        deadline = time.time() + 15
        while not sock.exists() and time.time() < deadline and runner.poll() is None:
            time.sleep(0.2)
        self.assertTrue(sock.exists(), "the runner didn't open its socket")
        r = self.cli("hello")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("hi from host-run", r.stdout)
        self.assertFalse(Path(self.home, ".config", "mnrh").exists())
        self.assertFalse(Path(self.home, ".local", "state", "mnrh").exists())


class Starting(unittest.TestCase):
    """ensure() оставляет отметку "запускается", пока исполнитель не начал слушать сокет."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        patcher = patch.multiple(host_run, STATE=self.tmp.name, STARTING=os.path.join(self.tmp.name, "host-run.starting"))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_ensure_marks_the_runner_as_starting(self):
        with patch.object(host_run, "ping", return_value=None), patch.object(host_run.subprocess, "Popen") as popen:
            popen.return_value.pid = os.getpid()  # живой процесс
            host_run.ensure()
        self.assertTrue(host_run.starting())

    def test_old_or_dead_start_is_not_starting(self):
        Path(host_run.STARTING).write_text(json.dumps({"pid": os.getpid(), "at": time.time() - host_run.STARTING_FOR - 1}))
        self.assertFalse(host_run.starting())
        dead = subprocess.Popen(["/usr/bin/true"])
        dead.wait()
        Path(host_run.STARTING).write_text(json.dumps({"pid": dead.pid, "at": time.time()}))
        self.assertFalse(host_run.starting())
        Path(host_run.STARTING).write_text("{")
        self.assertFalse(host_run.starting())
        os.remove(host_run.STARTING)
        self.assertFalse(host_run.starting())


class PhoneConfirm(unittest.TestCase):
    """Тот же запрос уходит на телефон: первый ответ решает, ответ с телефона закрывает окно."""

    def setUp(self):
        import remote_approve
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.phone, self.answers = root / "phone", root / "answers"
        self.answers.mkdir()
        window = root / "window"
        # окно, на которое никто не отвечает
        window.write_text("#!/bin/sh\nsleep 20\necho deny\n")
        window.chmod(0o755)
        for p in (patch.object(host_run, "PHONE_DIR", str(self.phone)), patch.object(host_run, "confirm_helper", return_value=str(window)),
                  patch.object(remote_approve, "ANSWERS_DIR", str(self.answers)), patch.object(remote_approve, "phone_ready", return_value=True)):
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(self.tmp.cleanup)
        self.change = host_run.Change("add", "ios", None, {"cwd": "/tmp", "run": ["xcodebuild"], "args": False}, None, None)

    def ask_in_background(self):
        a, b = socket.socketpair()
        self.addCleanup(a.close)
        self.addCleanup(b.close)
        out = {}
        t = threading.Thread(target=lambda: out.update(answer=host_run.ask_human(a, self.change)))
        t.start()
        for _ in range(100):
            found = list(self.phone.glob("*.json")) if self.phone.exists() else []
            if found:
                return t, out, json.loads(found[0].read_text())
            time.sleep(0.05)
        self.fail("no phone request")

    def answer(self, req, decision, digest=None):
        import remote_approve
        want = digest or remote_approve.digest(req["rid"], req["sid"], req["tool"], req["text"], req["note"], req["warning"], req["project"])
        (self.answers / f"{req['rid']}.json").write_text(json.dumps({"decision": decision, "hash": want}))

    def test_phone_allow_closes_the_window(self):
        t, out, req = self.ask_in_background()
        self.assertEqual(req["tool"], "host-run")
        self.assertIn("xcodebuild", req["text"])
        started = time.monotonic()
        self.answer(req, "allow")
        t.join(10)
        self.assertEqual(out["answer"], "allow")
        self.assertLess(time.monotonic() - started, 5)
        # запрос и ответ убраны: ответ одноразовый
        self.assertEqual(list(self.phone.glob("*.json")), [])
        self.assertEqual(list(self.answers.glob("*.json")), [])

    def test_phone_deny(self):
        t, out, req = self.ask_in_background()
        self.answer(req, "deny")
        t.join(10)
        self.assertEqual(out["answer"], "phone-deny")
        self.assertEqual(host_run.answer_text("phone-deny"), "отказ на телефоне")

    def test_answer_for_another_text_is_ignored(self):
        t, out, req = self.ask_in_background()
        self.answer(req, "allow", digest="0" * 64)
        t.join(1.5)
        self.assertTrue(t.is_alive())
        self.answer(req, "deny")
        t.join(10)
        self.assertEqual(out["answer"], "phone-deny")

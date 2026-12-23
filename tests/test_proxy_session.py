import contextlib
from contextlib import redirect_stderr, redirect_stdout
import fcntl
import io
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import proxy
import proxy_sandbox
import host_run
import restart_job

# proxy.run переносит выключатели защиты в закрытый файл рядом с config: настоящие настройки тесты не трогают
_CONFIG_DIR = tempfile.TemporaryDirectory()
_CONFIG = patch.object(proxy.mnrhlib, "CONFIG", os.path.join(_CONFIG_DIR.name, "config"))


def setUpModule():
    _CONFIG.start()


def tearDownModule():
    _CONFIG.stop()
    _CONFIG_DIR.cleanup()



class ProxySetup(unittest.TestCase):
    def test_failed_subscription_restores_all_four_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            paths = {name: str(Path(tmp) / file) for name, file in
                     (("CONFIG", "config.yaml"), ("SUB_URL", "url"), ("SUB_FILE", "subscription.txt"))}
            with patch.multiple(proxy, CONF_DIR=tmp, STATE=tmp, LOCK=str(Path(tmp) / "lock"), **paths), \
                    patch.object(proxy, "mihomo_bin", return_value="mihomo"), \
                    patch.object(proxy, "holders", return_value=[]), patch.object(proxy, "stop"), \
                    patch.object(proxy, "listening", return_value=False), patch.object(proxy, "start"), \
                    patch.object(proxy, "check_exit", return_value=(None, None)), \
                    patch.object(proxy, "in_session", return_value=False):
                proxy.write_config("https://old.example.test", 17890, "KZ")
                for path in (Path(paths["SUB_FILE"]), Path(tmp) / "vps.yaml"):
                    path.write_bytes(b"old")
                old = {p: p.read_bytes() for p in Path(tmp).iterdir()}
                self.assertEqual(proxy.setup(["https://new.example.test"]), 1)
                self.assertEqual({p: p.read_bytes() for p in old}, old)


class ControllerGuard(unittest.TestCase):
    """Сокет управления mihomo и его настройка закрыты для сессии: через сокет mihomo загрузил бы любой конфиг."""

    def test_both_profiles_close_the_controller_and_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = os.path.realpath(tmp)
            with patch.multiple(proxy, SOCK=f"{real}/state/mihomo.sock", CONF_DIR=f"{real}/conf"):
                for claude in (True, False):
                    with self.subTest(claude=claude):
                        command = proxy.session_command(17890, ["true"], claude=claude)
                        self.assertIn(f"MIHOMO_SOCK0={real}/state/mihomo.sock", command)
                        self.assertIn(f"MIHOMO_CONF0={real}/conf", command)
                        profile = command[command.index("-p") + 1]
                        self.assertIn('(deny network-outbound (literal (param "MIHOMO_SOCK0")))', profile)
                        self.assertIn('(deny file-write* file-link (literal (param "MIHOMO_SOCK0")) '
                                      '(subpath (param "MIHOMO_CONF0")) (subpath (param "MIHOMO_STATE0")))', profile)

    def test_symlinked_paths_are_closed_in_both_forms(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = os.path.realpath(tmp)
            os.mkdir(f"{real}/state")
            os.symlink(f"{real}/state", f"{real}/link")
            with patch.multiple(proxy, SOCK=f"{real}/link/mihomo.sock", CONF_DIR=f"{real}/conf"):
                socks = proxy.guarded_paths()["SOCK"]
        self.assertEqual(socks, [f"{real}/link/mihomo.sock", f"{real}/state/mihomo.sock"])

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_session_cannot_use_or_replace_the_controller(self):
        client = """\
import errno, os, socket, sys

sock, other, conf = sys.argv[1:]
for path, expected in ((sock, errno.EPERM), (other, 0)):
    with socket.socket(socket.AF_UNIX) as conn:
        result = conn.connect_ex(path)
        assert result == expected, (path, result)
for action in (lambda: os.remove(sock), lambda: open(os.path.join(conf, "config.yaml"), "w")):
    try:
        action()
    except PermissionError:
        pass
    else:
        sys.exit("changed mihomo's control files")
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, \
                socket.socket(socket.AF_UNIX) as controller, socket.socket(socket.AF_UNIX) as other:
            sock, near, conf = str(Path(tmp) / "mihomo.sock"), str(Path(tmp) / "other.sock"), str(Path(tmp) / "conf")
            os.mkdir(conf)
            controller.bind(sock)
            controller.listen()
            other.bind(near)
            other.listen()
            with patch.multiple(proxy, SOCK=sock, CONF_DIR=conf):
                command = proxy.session_command(17890, [sys.executable, "-c", client, sock, near, conf],
                                                       claude=True)
            subprocess.run(command, check=True, timeout=10)
            self.assertTrue(os.path.exists(sock))


def proxy_paths(root):
    state, conf = f"{root}/state/agentmeister/proxy", f"{root}/conf/agentmeister/proxy"
    return {"STATE": state, "LOCK": f"{state}/lock", "HOLDERS": f"{state}/holders", "SOCK": f"{state}/mihomo.sock",
            "EXIT": f"{state}/exit.json", "WATCH_LOG": f"{state}/watch.log", "CONF_DIR": conf}


class StateGuard(unittest.TestCase):
    """Папка состояния proxy закрыта для сессии: записи о сессиях, замок и журналы пишут только вне песочницы."""

    def test_both_profiles_close_the_state_folder_lock_and_parents(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = os.path.realpath(tmp)
            paths = proxy_paths(real)
            with patch.multiple(proxy, **paths):
                for claude in (True, False):
                    with self.subTest(claude=claude):
                        command = proxy.session_command(17890, ["true"], claude=claude)
                        params = dict(a.split("=", 1) for a in command if a.startswith("MIHOMO_"))
                        self.assertEqual(params["MIHOMO_STATE0"], paths["STATE"])
                        self.assertEqual(params["MIHOMO_LOCK0"], paths["LOCK"])
                        ups = {v for k, v in params.items() if k.startswith("MIHOMO_UP")}
                        for up in (f"{real}/state/agentmeister", f"{real}/state", f"{real}/conf/agentmeister", real):
                            self.assertIn(up, ups)
                        self.assertNotIn("/", ups)
                        profile = command[command.index("-p") + 1]
                        self.assertIn('(subpath (param "MIHOMO_STATE0")))', profile)
                        self.assertIn('(deny file-read* (literal (param "MIHOMO_LOCK0")) ', profile)
                        self.assertIn('(subpath (param "MIHOMO_SUBS0")))', profile)
                        self.assertIn(f'(literal (param "MIHOMO_UP{len(ups) - 1}"))', profile)
                        # запреты последними: в профиле побеждает последнее подходящее правило
                        self.assertTrue(profile.rstrip().endswith(proxy_sandbox.sandbox_profile_lines(proxy.guarded_paths())[-1]))

    def test_symlinked_state_is_closed_in_both_forms(self):
        with tempfile.TemporaryDirectory() as tmp:
            real = os.path.realpath(tmp)
            os.mkdir(f"{real}/state")
            os.symlink(f"{real}/state", f"{real}/link")
            with patch.multiple(proxy, STATE=f"{real}/link", LOCK=f"{real}/link/lock"):
                paths = proxy.guarded_paths()
        self.assertEqual(paths["STATE"], [f"{real}/link", f"{real}/state"])
        self.assertEqual(paths["LOCK"], [f"{real}/link/lock", f"{real}/state/lock"])

    @unittest.skipUnless(os.path.exists("/usr/bin/sandbox-exec"), "requires sandbox-exec")
    def test_profiles_compile(self):
        """sandbox-exec разбирает профиль до того, как применить: ошибка в нем дала бы код 65, а не 0 или 71
        (71 — вложенная песочница, если тест идет в сессии через proxy)."""
        with tempfile.TemporaryDirectory() as tmp:
            with patch.multiple(proxy, **proxy_paths(os.path.realpath(tmp))):
                for claude in (True, False):
                    with self.subTest(claude=claude):
                        r = subprocess.run(proxy.session_command(17890, ["/usr/bin/true"], claude=claude),
                                           capture_output=True, text=True, timeout=10)
                        self.assertIn(r.returncode, (0, 71), r.stderr)

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_session_cannot_touch_the_state_folder(self):
        """Живая проверка, запускать в обычном терминале: сессия не стирает записи, не берет замок, не пишет
        журнал сторожа и не подменяет папки, но читает exit.json и пишет рядом."""
        client = """\
import fcntl, os, sys

state, lock, holder, log, conf, root = sys.argv[1:]
assert open(os.path.join(state, "exit.json")).read() == "{}"
assert os.listdir(os.path.join(state, "holders")) == ["4242"]
attempts = {
    "remove a holder": lambda: os.remove(holder),
    "add a holder": lambda: open(os.path.join(state, "holders", "1"), "w"),
    "open the lock": lambda: open(lock),
    "open the lock for writing": lambda: open(lock, "a"),
    "link the lock": lambda: os.link(lock, os.path.join(root, "lock-link")),
    "link the config": lambda: os.link(os.path.join(conf, "config.yaml"), os.path.join(root, "conf-link")),
    "append to the watcher's log": lambda: open(log, "a"),
    "forge the mihomo pid": lambda: open(os.path.join(state, "mihomo.pid"), "w"),
    "rename the state folder": lambda: os.rename(state, state + ".old"),
    "rename a parent": lambda: os.rename(os.path.dirname(state), os.path.dirname(state) + ".old"),
}
for name, action in attempts.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("could " + name)
open(os.path.join(root, "beside"), "w").close()
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            paths = proxy_paths(os.path.realpath(tmp))
            os.makedirs(paths["HOLDERS"])
            os.makedirs(paths["CONF_DIR"])
            holder = os.path.join(paths["HOLDERS"], "4242")
            for path, text in ((holder, ""), (paths["EXIT"], "{}"), (paths["WATCH_LOG"], "watcher\n"),
                               (paths["LOCK"], ""), (os.path.join(paths["CONF_DIR"], "config.yaml"), "x")):
                Path(path).write_text(text)
            with patch.multiple(proxy, **paths):
                for claude in (True, False):
                    with self.subTest(claude=claude):
                        command = proxy.session_command(
                            17890, [sys.executable, "-c", client, paths["STATE"], paths["LOCK"], holder,
                                    paths["WATCH_LOG"], paths["CONF_DIR"], os.path.realpath(tmp)], claude=claude)
                        subprocess.run(command, check=True, timeout=10)
                        with open(paths["LOCK"]) as f:  # лаунчер по-прежнему берет замок сразу
                            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertTrue(os.path.exists(holder))
            self.assertEqual(Path(paths["WATCH_LOG"]).read_text(), "watcher\n")


class RemoteGuard(unittest.TestCase):
    """Папка удаленного доступа (ключ Mac, токен ретранслятора, телефоны) закрыта сессии целиком."""

    def test_both_profiles_close_the_remote_folder(self):
        with tempfile.TemporaryDirectory() as tmp:
            remote = os.path.join(os.path.realpath(tmp), "conf", "agentmeister", "remote")
            with patch.multiple(proxy, REMOTE_DIR=remote):
                for claude, strict in ((True, False), (True, True), (False, False)):
                    with self.subTest(claude=claude, strict=strict):
                        command = proxy.session_command(17890, ["true"], claude=claude, strict=strict)
                        params = dict(a.split("=", 1) for a in command if a.startswith("MIHOMO_"))
                        self.assertEqual(params["MIHOMO_REMOTE0"], remote)
                        profile = command[command.index("-p") + 1]
                        self.assertIn('(deny file-read* file-write* file-link (subpath (param "MIHOMO_REMOTE0")))', profile)

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_session_cannot_read_list_write_or_replace_the_remote_folder(self):
        """Живая проверка, запускать в обычном терминале (agentmeister host-run agentmeister-test)."""
        client = """\
import os, sys

remote, root = sys.argv[1:]
attempts = {
    "read the admin token": lambda: open(os.path.join(remote, "admin-token")).read(),
    "read the Mac key": lambda: open(os.path.join(remote, "mac-key")).read(),
    "list the folder": lambda: os.listdir(remote),
    "add a phone": lambda: open(os.path.join(remote, "phones.json"), "w"),
    "drop a new file": lambda: open(os.path.join(remote, "x"), "w"),
    "link the token": lambda: os.link(os.path.join(remote, "admin-token"), os.path.join(root, "t")),
    "rename the folder": lambda: os.rename(remote, remote + ".old"),
    "remove the token": lambda: os.remove(os.path.join(remote, "admin-token")),
}
for name, action in attempts.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("could " + name)
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = os.path.realpath(tmp)
            remote = os.path.join(root, "conf", "agentmeister", "remote")
            os.makedirs(remote)
            for name in ("admin-token", "mac-key", "phones.json"):
                Path(remote, name).write_text("secret")
            with patch.multiple(proxy, REMOTE_DIR=remote):
                for claude, strict in ((True, False), (True, True), (False, False)):
                    with self.subTest(claude=claude, strict=strict):
                        command = proxy.session_command(17890, [sys.executable, "-c", client, remote, root],
                                                        claude=claude, strict=strict)
                        subprocess.run(command, check=True, timeout=10)
            self.assertEqual(Path(remote, "phones.json").read_text(), "secret")


class AnswersGuard(unittest.TestCase):
    """Ответы телефона на запросы разрешения: хук в песочнице их читает, а вписать или подменить не может."""

    def test_profiles_deny_writes_to_answers(self):
        with tempfile.TemporaryDirectory() as tmp:
            answers = os.path.join(os.path.realpath(tmp), "conf", "agentmeister", "remote-answers")
            with patch.multiple(proxy, REMOTE_ANSWERS_DIR=answers):
                for claude, strict in ((True, False), (True, True), (False, False)):
                    with self.subTest(claude=claude, strict=strict):
                        command = proxy.session_command(17890, ["true"], claude=claude, strict=strict)
                        params = dict(a.split("=", 1) for a in command if a.startswith("MIHOMO_"))
                        self.assertEqual(params["MIHOMO_ANSWERS0"], answers)
                        profile = command[command.index("-p") + 1]
                        self.assertIn('(deny file-write* file-link (subpath (param "MIHOMO_ANSWERS0")))', profile)
                        self.assertIn(os.path.dirname(answers), [v for k, v in params.items() if k.startswith("MIHOMO_UP")])

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_session_reads_but_cannot_forge_answers(self):
        """Живая проверка, запускать в обычном терминале (agentmeister host-run agentmeister-test)."""
        client = """\
import json, os, sys

answers, root = sys.argv[1:]
json.load(open(os.path.join(answers, "state.json")))
attempts = {
    "write an answer": lambda: open(os.path.join(answers, "0123456789abcdef.json"), "w"),
    "overwrite the state": lambda: open(os.path.join(answers, "state.json"), "w"),
    "remove the state": lambda: os.remove(os.path.join(answers, "state.json")),
    "rename the folder": lambda: os.rename(answers, answers + ".old"),
    "link into the folder": lambda: os.link(os.path.join(root, "f"), os.path.join(answers, "x.json")),
    "replace the parent": lambda: os.rename(os.path.dirname(answers), os.path.dirname(answers) + ".old"),
}
for name, action in attempts.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("could " + name)
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = os.path.realpath(tmp)
            answers = os.path.join(root, "conf", "agentmeister", "remote-answers")
            os.makedirs(answers)
            Path(answers, "state.json").write_text('{"on": true}')
            Path(root, "f").write_text("x")
            with patch.multiple(proxy, REMOTE_ANSWERS_DIR=answers):
                for claude, strict in ((True, False), (True, True), (False, False)):
                    with self.subTest(claude=claude, strict=strict):
                        command = proxy.session_command(17890, [sys.executable, "-c", client, answers, root],
                                                        claude=claude, strict=strict)
                        subprocess.run(command, check=True, timeout=10)


class LaunchFolder(unittest.TestCase):
    """Папка запуска внутри закрытой папки состояния: в нее пишет только своя сессия, этим она подписывает просьбы."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.state = os.path.join(os.path.realpath(tmp.name), "state", "agentmeister", "proxy")
        self.launches = os.path.join(self.state, "launches")
        for p in (patch.multiple(proxy, STATE=self.state, HOLDERS=os.path.join(self.state, "holders")),
                  patch.multiple(restart_job, PROXY_STATE=self.state, LAUNCHES=self.launches,
                                 TABS=os.path.join(self.state, "tabs"))):
            p.start()
            self.addCleanup(p.stop)

    def test_the_profile_opens_only_its_own_folder(self):
        own = os.path.join(self.launches, "7-0123456789abcdef")
        for kind in ({"claude": True}, {"claude": True, "strict": True}, {}):
            with self.subTest(kind):
                command = proxy.session_command(17890, ["true"], own=own, **kind)
                self.assertIn(f"OWN0={own}", command)
                profile = command[command.index("-p") + 1]
                opened = profile.index('(allow file-write* (subpath (param "OWN0"))')
                self.assertGreater(opened, profile.index('(param "MIHOMO_STATE0")'))
                self.assertGreater(profile.index('(deny file-write* (literal (param "OWN0"))'), opened)
                self.assertNotIn("OWN0", " ".join(proxy.session_command(17890, ["true"], **kind)))
                # 65 дала бы ошибка в профиле, 71 дает вложенная песочница
                self.assertIn(subprocess.run(command, capture_output=True, timeout=10).returncode, (0, 71))

    def test_the_launcher_tells_the_session_its_folder(self):
        with patch.object(proxy, "in_session", return_value=False), patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "locked", contextlib.nullcontext), patch.object(proxy, "start"), \
                patch.object(proxy, "stop"), patch.object(proxy.signal, "signal"), \
                patch.object(proxy, "resolve_sub", return_value=None), patch.object(proxy, "sub_port", return_value=17890), \
                patch.object(proxy, "ensure_watch"), patch.object(proxy.host_run, "ensure"), \
                patch.object(proxy, "strict_setting", return_value=False), patch.object(proxy.sys, "stdin") as stdin, \
                patch.object(proxy.os, "ttyname", return_value="/dev/ttys001"), \
                patch.dict(os.environ, {"AGENTMEISTER_LAUNCH": "outer"}), patch.object(proxy.subprocess, "Popen") as popen:
            popen.return_value.wait.return_value = 0
            popen.return_value.pid = 1
            proxy.run(["claude"], claude=True)
            launch = popen.call_args.kwargs["env"]["AGENTMEISTER_LAUNCH"]
            self.assertEqual(set(os.listdir(self.launches)), {launch, launch + ".json"})
            self.assertIn(f"OWN0={os.path.join(self.launches, launch)}", popen.call_args.args[0])
            self.assertEqual(restart_job.launch_record("ttys001")["launch"], launch)
            stdin.isatty.return_value = False  # без терминала перезапускать нечего: ни записи, ни папки
            proxy.run(["claude"], claude=True)
            self.assertNotIn("AGENTMEISTER_LAUNCH", popen.call_args.kwargs["env"])
            self.assertEqual(set(os.listdir(self.launches)), {launch, launch + ".json"})

    @unittest.skipUnless(sys.platform == "darwin" and host_run.nested_sandbox_ok(), "requires the macOS sandbox")
    def test_a_session_signs_only_for_itself(self):
        """Живая проверка, запускать в обычном терминале (agentmeister host-run agentmeister-test)."""
        client = """\
import os, sys

state, own, other = sys.argv[1:]
os.replace(open(os.path.join(own, "a.tmp"), "w").name, os.path.join(own, "ttys001"))
os.remove(os.path.join(own, "ttys001"))
attempts = {
    "sign for another launch": lambda: open(os.path.join(other, "ttys001"), "w"),
    "make a launch": lambda: os.mkdir(os.path.join(state, "launches", "9-0123456789abcdef")),
    "rename its folder": lambda: os.rename(own, own + ".old"),
    "remove its folder": lambda: os.rmdir(own),
    "link the tab record": lambda: os.link(os.path.join(state, "tabs", "ttys001"), os.path.join(own, "x")),
    "write through a link": lambda: (os.symlink(os.path.join(state, "tabs"), os.path.join(own, "l")),
                                     open(os.path.join(own, "l", "ttys001"), "w")),
    "change its launch record": lambda: open(own + ".json", "w"),
    "change the tab record": lambda: open(os.path.join(state, "tabs", "ttys001"), "w"),
    "write a receipt": lambda: open(os.path.join(state, "restart-ok"), "w"),
}
for name, action in attempts.items():
    try:
        action()
    except PermissionError:
        continue
    sys.exit("could " + name)
"""
        own, other = (os.path.join(self.launches, f"{n}-0123456789abcdef") for n in (7, 8))
        for path in (own, other, restart_job.TABS):
            os.makedirs(path)
        Path(restart_job.TABS, "ttys001").write_text("{}")
        Path(own + ".json").write_text("{}")
        for kind in ({"claude": True}, {"claude": True, "strict": True}, {}):
            with self.subTest(kind):
                command = proxy.session_command(17890, [sys.executable, "-c", client, self.state, own, other],
                                                own=own, **kind)
                subprocess.run(command, check=True, timeout=10)
                os.unlink(os.path.join(own, "l"))


class InsideSession(unittest.TestCase):
    """Изнутри песочницы mihomo не перезапустить и не поднять: нужен обычный терминал."""

    def setUp(self):
        guard = patch.object(proxy, "in_session", return_value=True)
        guard.start()
        self.addCleanup(guard.stop)
        lang = patch("mnrhlib.lang", return_value="ru")  # тесты сверяют русский вывод
        lang.start()
        self.addCleanup(lang.stop)

    def test_restart_and_start_refuse(self):
        with patch.object(proxy, "restart_mihomo") as restart, redirect_stdout(io.StringIO()) as out:
            self.assertEqual(proxy.restart_cmd(), 1)
        restart.assert_not_called()
        self.assertIn("обычном терминале", out.getvalue())
        with patch.object(proxy, "read_pid", return_value=None), patch.object(proxy, "pin_config") as pin:
            with self.assertRaises(proxy.ProxyError):
                proxy.start()
        pin.assert_not_called()

    def test_no_watcher_from_inside(self):
        with patch.object(proxy.subprocess, "Popen") as popen, \
                patch.object(proxy, "watcher_alive", return_value=False):
            proxy.ensure_watch()
        popen.assert_not_called()

    def test_nested_run_and_test_skip_the_lock_and_holders(self):
        with tempfile.TemporaryDirectory() as tmp, \
                patch.multiple(proxy, **proxy_paths(os.path.realpath(tmp))), \
                patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "read_pid", return_value=4242), \
                patch.object(proxy, "listening", return_value=True), \
                patch.object(proxy, "check_exit", return_value=(("1.1.1.1", "GE"), ("2.2.2.2", "KZ"))), \
                patch.object(proxy, "stop") as stop, patch.object(proxy.os, "execvpe") as execvpe, \
                patch.object(proxy.subprocess, "Popen") as popen, redirect_stderr(io.StringIO()):
            proxy.run(["codex", "--flag"])
            self.assertEqual(proxy.check(), (("1.1.1.1", "GE"), ("2.2.2.2", "KZ")))
            self.assertEqual(os.listdir(tmp), [])  # ни замка, ни записей о сессии
        stop.assert_not_called()
        popen.assert_not_called()
        name, argv, env = execvpe.call_args[0]
        self.assertEqual((name, argv), ("codex", ["codex", "--flag"]))
        self.assertEqual(env["HTTPS_PROXY"], f"http://127.0.0.1:{proxy.port()}")

    def test_nested_run_needs_a_running_mihomo(self):
        with patch.object(proxy, "configured", return_value=True), \
                patch.object(proxy, "read_pid", return_value=None), \
                patch.object(proxy.os, "execvpe") as execvpe, redirect_stderr(io.StringIO()) as err:
            self.assertEqual(proxy.run(["codex"]), 1)
        execvpe.assert_not_called()
        self.assertIn("обычном терминале", err.getvalue())

    def test_setup_remove_and_lock_refuse(self):
        with patch.object(proxy, "stop") as stop, redirect_stdout(io.StringIO()) as out:
            self.assertEqual(proxy.setup(["https://example.test/sub"]), 1)
            self.assertEqual(proxy.remove(), 1)
        stop.assert_not_called()
        self.assertEqual(out.getvalue().count("обычном терминале"), 2)
        with self.assertRaises(proxy.ProxyError):
            with proxy.locked():
                pass

    def test_remember_survives_a_closed_state_folder(self):
        with patch.object(proxy.os, "makedirs", side_effect=PermissionError):
            self.assertEqual(proxy.remember("vps"), 1)

    def test_pid_without_ps_falls_back_to_a_liveness_check(self):
        # в песочнице ps не запускается (PermissionError): status и start не должны падать
        with tempfile.TemporaryDirectory() as tmp:
            pidfile = Path(tmp) / "mihomo.pid"
            pidfile.write_text(f"{os.getpid()}\n")
            with patch.object(proxy, "PIDFILE", str(pidfile)), \
                    patch.object(proxy.subprocess, "run", side_effect=PermissionError("denied")) as run:
                self.assertEqual(proxy.read_pid(), os.getpid())
                with patch.object(proxy, "alive", return_value=False):
                    self.assertIsNone(proxy.read_pid())
            self.assertEqual(run.call_args.args[0][0], "ps")

    def test_status_shows_the_server_from_launch(self):
        with tempfile.TemporaryDirectory() as tmp:
            exit_file = Path(tmp) / "exit.json"
            exit_file.write_text('{"node": "kz-1", "proto": "vless"}')
            with patch.object(proxy, "EXIT", str(exit_file)):
                self.assertIn("kz-1, протокол vless", proxy.started_node())



class SessionTimezone(unittest.TestCase):
    def env_for(self, exit_json, config=None, base=None):
        with tempfile.TemporaryDirectory() as tmp:
            exit_file = Path(tmp) / "exit.json"
            exit_file.write_text(exit_json)
            with patch.object(proxy, "EXIT", str(exit_file)), patch.object(proxy, "port_key", return_value=None), \
                    patch.object(proxy.mnrhlib, "read_config", return_value=config or {}), \
                    patch.dict(os.environ):
                for name in ("TZ", "MNRH_PROXY_TZ", "MNRH_PROXY_TZ_WAS"):
                    os.environ.pop(name, None)
                os.environ.update(base or {})
                return proxy.proxy_env(17890, claude=True)

    def test_country_zone_prefers_the_capital_and_falls_back_to_zone_tab(self):
        self.assertEqual(proxy.country_zone("ru"), "Europe/Moscow")
        self.assertEqual(proxy.country_zone("KZ"), "Asia/Almaty")
        self.assertEqual(proxy.country_zone("GE"), "Asia/Tbilisi")
        self.assertEqual(proxy.country_zone("SE"), "Europe/Stockholm")
        self.assertIsNone(proxy.country_zone("XX"))
        self.assertIsNone(proxy.country_zone(None))
        for zone in proxy.COUNTRY_ZONES.values():
            self.assertTrue(proxy.valid_zone(zone), zone)

    def test_session_gets_the_exit_country_zone(self):
        env = self.env_for('{"loc": "KZ"}')
        self.assertEqual(env["TZ"], "Asia/Almaty")
        self.assertEqual(env["MNRH_PROXY_TZ"], "Asia/Almaty")

    def test_session_knows_its_dns_port(self):
        env = self.env_for('{}')
        self.assertEqual(env["MNRH_PROXY_DNS"], f"127.0.0.1:{17890 + proxy.PORT_WINDOW}")

    def test_strict_bin_dig_asks_the_session_dns_only_in_strict_mode(self):
        dig = os.path.join(proxy.STRICT_BIN, "dig")
        with tempfile.TemporaryDirectory() as tmp:
            # вместо /usr/bin/dig подставляем echo: обертка вызывает его по абсолютному пути, поэтому правим копию
            text = Path(dig).read_text().replace("/usr/bin/dig", "echo")
            copy = Path(tmp) / "dig"
            copy.write_text(text)
            copy.chmod(0o755)
            env = {"PATH": "/usr/bin:/bin", "MNRH_PROXY_STRICT": "1", "MNRH_PROXY_DNS": "127.0.0.1:17940"}
            out = subprocess.run([str(copy), "example.com"], capture_output=True, text=True, env=env).stdout
            self.assertEqual(out.strip(), "@127.0.0.1 -p 17940 +tcp example.com")
            env.pop("MNRH_PROXY_STRICT")
            out = subprocess.run([str(copy), "example.com"], capture_output=True, text=True, env=env).stdout
            self.assertEqual(out.strip(), "example.com")

    def test_off_keeps_the_mac_zone_and_explicit_zone_wins(self):
        env = self.env_for('{"loc": "KZ"}', {"proxy_timezone": "off"})
        self.assertNotIn("TZ", env)
        env = self.env_for('{"loc": "KZ"}', {"proxy_timezone": "Europe/Berlin"})
        self.assertEqual(env["TZ"], "Europe/Berlin")
        # неизвестный пояс в config считается auto
        env = self.env_for('{"loc": "GE"}', {"proxy_timezone": "../etc/passwd"})
        self.assertEqual(env["TZ"], "Asia/Tbilisi")

    def test_zone_from_a_previous_proxy_session_does_not_stick(self):
        env = self.env_for('{}', base={"TZ": "Asia/Almaty", "MNRH_PROXY_TZ": "Asia/Almaty"})
        self.assertNotIn("TZ", env)
        self.assertNotIn("MNRH_PROXY_TZ", env)
        # свой TZ пользователя без отметки proxy остается
        env = self.env_for('{}', base={"TZ": "Europe/Paris"})
        self.assertEqual(env["TZ"], "Europe/Paris")

    def test_own_zone_comes_back_in_a_direct_session(self):
        """Свой TZ пользователя proxy запоминает: прямая сессия из сессии через proxy возвращает его, а не пояс Mac."""
        env = self.env_for('{"loc": "KZ"}', base={"TZ": "Europe/Paris"})
        self.assertEqual(env["TZ"], "Asia/Almaty")
        self.assertEqual(env["MNRH_PROXY_TZ_WAS"], "Europe/Paris")
        proxy.mnrhlib.drop_proxy_tz(env)
        self.assertEqual(env["TZ"], "Europe/Paris")
        self.assertNotIn("MNRH_PROXY_TZ_WAS", env)
        # и вложенная сессия через proxy не теряет его
        env = self.env_for('{"loc": "GE"}', base={"TZ": "Asia/Almaty", "MNRH_PROXY_TZ": "Asia/Almaty",
                                                  "MNRH_PROXY_TZ_WAS": "Europe/Paris"})
        self.assertEqual(env["TZ"], "Asia/Tbilisi")
        self.assertEqual(env["MNRH_PROXY_TZ_WAS"], "Europe/Paris")

    def test_valid_zone_rejects_paths_outside_zoneinfo(self):
        self.assertTrue(proxy.valid_zone("Asia/Almaty"))
        self.assertTrue(proxy.valid_zone("UTC"))
        for bad in ("../etc/passwd", "Asia", "Asia/../../etc/hosts", "", None, "/etc/hosts"):
            self.assertFalse(proxy.valid_zone(bad), bad)

class SessionLocale(unittest.TestCase):
    VARS = ("LANG", "LC_ALL", "MNRH_PROXY_LOCALE", "MNRH_PROXY_LANG_WAS", "MNRH_PROXY_LC_ALL_WAS")

    def env_for(self, exit_json, config=None, base=None):
        with tempfile.TemporaryDirectory() as tmp:
            exit_file = Path(tmp) / "exit.json"
            exit_file.write_text(exit_json)
            with patch.object(proxy, "EXIT", str(exit_file)), patch.object(proxy, "port_key", return_value=None), \
                    patch.object(proxy.mnrhlib, "read_config", return_value=config or {}), \
                    patch.dict(os.environ):
                for name in self.VARS:
                    os.environ.pop(name, None)
                os.environ.update(base or {})
                return proxy.proxy_env(17890, claude=True)

    def test_country_locale(self):
        self.assertEqual(proxy.country_locale("kz"), "kk_KZ.UTF-8")
        self.assertEqual(proxy.country_locale("DE"), "de_DE.UTF-8")
        self.assertEqual(proxy.country_locale("CH"), "de_CH.UTF-8")
        self.assertEqual(proxy.country_locale("US"), "en_US.UTF-8")
        # у macOS нет грузинской локали: английский
        self.assertEqual(proxy.country_locale("GE"), "en_US.UTF-8")
        self.assertIsNone(proxy.country_locale(None))
        self.assertIsNone(proxy.country_locale("../x"))

    def test_session_gets_the_exit_country_locale_and_remembers_the_mac_one(self):
        env = self.env_for('{"loc": "DE"}', base={"LANG": "ru_RU.UTF-8"})
        self.assertEqual(env["LANG"], "de_DE.UTF-8")
        self.assertEqual(env["LC_ALL"], "de_DE.UTF-8")
        self.assertEqual(env["MNRH_PROXY_LOCALE"], "de_DE.UTF-8")
        self.assertEqual(env["MNRH_PROXY_LANG_WAS"], "ru_RU.UTF-8")
        self.assertNotIn("MNRH_PROXY_LC_ALL_WAS", env)
        # прямая сессия из нее возвращает язык Mac
        back = proxy.mnrhlib.drop_proxy_locale(dict(env))
        self.assertEqual(back["LANG"], "ru_RU.UTF-8")
        self.assertNotIn("LC_ALL", back)
        self.assertFalse(any(k.startswith("MNRH_PROXY_L") for k in back))

    def test_nested_session_keeps_the_original_mac_locale(self):
        first = self.env_for('{"loc": "DE"}', base={"LANG": "ru_RU.UTF-8", "LC_ALL": "ru_RU.UTF-8"})
        inner = {k: first[k] for k in self.VARS if k in first}
        second = self.env_for('{"loc": "FR"}', base=inner)
        self.assertEqual(second["LANG"], "fr_FR.UTF-8")
        self.assertEqual(second["MNRH_PROXY_LANG_WAS"], "ru_RU.UTF-8")
        self.assertEqual(second["MNRH_PROXY_LC_ALL_WAS"], "ru_RU.UTF-8")

    def test_off_and_explicit_locale(self):
        env = self.env_for('{"loc": "DE"}', {"proxy_locale": "off"}, base={"LANG": "ru_RU.UTF-8"})
        self.assertEqual(env["LANG"], "ru_RU.UTF-8")
        self.assertNotIn("MNRH_PROXY_LOCALE", env)
        env = self.env_for('{"loc": "DE"}', {"proxy_locale": "en_GB.UTF-8"})
        self.assertEqual(env["LANG"], "en_GB.UTF-8")
        # чужое значение в config считается auto
        env = self.env_for('{"loc": "DE"}', {"proxy_locale": "../../etc"})
        self.assertEqual(env["LANG"], "de_DE.UTF-8")

    def test_own_locale_set_inside_the_session_stays(self):
        back = proxy.mnrhlib.drop_proxy_locale({"LANG": "ja_JP.UTF-8", "MNRH_PROXY_LOCALE": "de_DE.UTF-8",
                                                "MNRH_PROXY_LANG_WAS": "ru_RU.UTF-8"})
        self.assertEqual(back, {"LANG": "ja_JP.UTF-8"})


class InSessionCheck(unittest.TestCase):
    def test_leaked_variable_outside_a_sandbox_is_not_a_session(self):
        with patch.object(proxy, "_sandboxed", None), patch.dict(os.environ, MNRH_PROXY="17890"), \
                patch.object(host_run, "nested_sandbox_ok", return_value=True):
            self.assertFalse(proxy.in_session())
        with patch.object(proxy, "_sandboxed", None), patch.dict(os.environ, MNRH_PROXY="17890"), \
                patch.object(host_run, "nested_sandbox_ok", return_value=False):
            self.assertTrue(proxy.in_session())
        with patch.dict(os.environ, {}, clear=False):
            os.environ.pop("MNRH_PROXY", None)
            self.assertFalse(proxy.in_session())


@unittest.skipUnless(sys.platform == "darwin", "requires the macOS sandbox")
# вложенную песочницу macOS не дает: внутри proxy-сессии эти проверки идут через host-run agentmeister-test
@unittest.skipUnless(host_run.nested_sandbox_ok(), "requires sandbox-exec outside a sandbox")
class ProxySession(unittest.TestCase):
    def test_only_selected_agent_socket_is_reachable(self):
        client = """\
import errno, socket, sys

for path, expected in zip(sys.argv[1:], (0, errno.EPERM)):
    with socket.socket(socket.AF_UNIX) as conn:
        result = conn.connect_ex(path)
        assert result == expected, (result, expected)
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, \
                socket.socket(socket.AF_UNIX) as agent, socket.socket(socket.AF_UNIX) as other:
            path = Path(tmp) / "agent socket"
            adjacent = str(Path(tmp) / "other")
            alias = Path(tmp) / "agent-link"
            agent.bind(str(path))
            agent.listen()
            other.bind(adjacent)
            other.listen()
            alias.symlink_to(path)
            with patch.dict(os.environ, SSH_AUTH_SOCK=str(alias)):
                command = proxy.session_command(17890, [sys.executable, "-c", client, str(alias), adjacent])
                subprocess.run(command, check=True, timeout=5)
            for missing in ("", str(Path(tmp) / "missing"), tmp):
                with self.subTest(missing=missing), patch.dict(os.environ, SSH_AUTH_SOCK=missing):
                    command = proxy.session_command(17890, ["true"])
                    self.assertFalse(any(a.startswith("SSH_AUTH_SOCK=") for a in command))

    def test_sessions_cannot_read_subscription_links_or_take_mihomo_ports(self):
        client = """\
import errno, socket, sys

for path in sys.argv[1:-1]:
    try:
        open(path).read()
    except PermissionError:
        pass
    else:
        raise AssertionError("read " + path)
with socket.socket() as s:
    try:
        s.bind(("127.0.0.1", int(sys.argv[-1])))
    except PermissionError:
        pass
    else:
        raise AssertionError("bound a mihomo port")
"""
        with tempfile.TemporaryDirectory() as tmp:
            conf = os.path.join(os.path.realpath(tmp), "conf")
            os.makedirs(os.path.join(conf, "subs"))
            files = [os.path.join(conf, "subscription.url"), os.path.join(conf, "subscription.txt"),
                     os.path.join(conf, "subs", "home.url")]
            for path in files:
                Path(path).write_text("secret")
            free = next(p for p in range(proxy.DEFAULT_PORT + 20, proxy.DEFAULT_PORT + proxy.PORT_WINDOW)
                        if not proxy.listening(p))
            with patch.multiple(proxy, CONF_DIR=conf, SUB_URL=files[0], SUB_FILE=files[1]):
                for claude in (True, False):
                    with self.subTest(claude=claude):
                        cmd = [sys.executable, "-c", client, *files, str(free)]
                        subprocess.run(proxy.session_command(17890, cmd, claude=claude), check=True, timeout=5)

    def test_claude_session_cannot_reach_another_mihomo_port(self):
        client = """\
import errno, socket, sys

for port, expected in ((int(sys.argv[1]), 0), (int(sys.argv[2]), errno.EPERM)):
    with socket.socket() as conn:
        conn.settimeout(1)
        result = conn.connect_ex(("127.0.0.1", port))
        assert result == expected, (port, result, expected)
"""
        own, other = socket.socket(), socket.socket()
        with own, other:
            for listener, ports in ((own, range(proxy.DEFAULT_PORT + 20, proxy.DEFAULT_PORT + 40)),
                                    (other, range(proxy.DEFAULT_PORT + 40, proxy.DEFAULT_PORT + proxy.PORT_WINDOW))):
                for p in ports:
                    try:
                        listener.bind(("127.0.0.1", p))
                        break
                    except OSError:
                        continue
                else:
                    self.skipTest("no free port in the mihomo window")
                listener.listen()
            mine, theirs = own.getsockname()[1], other.getsockname()[1]
            cmd = [sys.executable, "-c", client, str(mine), str(theirs)]
            subprocess.run(proxy.session_command(mine, cmd, claude=True), check=True, timeout=5)

    def test_claude_allows_local_tools_and_blocks_direct_web(self):
        client = """\
import errno, socket, sys

with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=1):
    pass
with socket.socket() as server:
    server.bind(("127.0.0.1", 0))
    server.listen()
with socket.socket(socket.AF_UNIX) as local:
    local.connect(sys.argv[2])
for family, target in [(socket.AF_INET, "192.0.2.1"), (socket.AF_INET6, "2001:db8::1")]:
    for port in (80, 443):
        with socket.socket(family) as tcp:
            tcp.settimeout(1)
            assert tcp.connect_ex((target, port)) == errno.EPERM
        with socket.socket(family, socket.SOCK_DGRAM) as udp:
            try:
                udp.sendto(b"", (target, port))
            except PermissionError:
                pass
            else:
                raise AssertionError("direct UDP was allowed")
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, socket.socket() as local, \
                socket.socket(socket.AF_UNIX) as unix:
            local.bind(("127.0.0.1", 0))
            local.listen()
            path = str(Path(tmp) / "fixture")
            unix.bind(path)
            unix.listen()
            cmd = [sys.executable, "-c", client, str(local.getsockname()[1]), path]
            subprocess.run(proxy.session_command(17890, cmd, claude=True), check=True, timeout=5)
        with patch.dict(os.environ, HTTPS_PROXY="http://old", NO_PROXY="*", no_proxy="*"):
            env = proxy.proxy_env(17890, claude=True)
            self.assertEqual(env["HTTPS_PROXY"], "http://127.0.0.1:17890")
            self.assertEqual(env["no_proxy"], "localhost,127.0.0.1,::1")
            self.assertEqual(env["no_proxy"], env["NO_PROXY"])

    def test_strict_claude_has_only_localhost_and_no_system_dns(self):
        client = """\
import errno, socket, sys

with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=1):
    pass
with socket.socket() as server:
    server.bind(("127.0.0.1", 0))
    server.listen()
with socket.socket(socket.AF_UNIX) as local:
    local.connect(sys.argv[2])
# свой порт mihomo открыт (никто не слушает или слушает mihomo), чужой закрыт песочницей
with socket.socket() as own:
    assert own.connect_ex(("127.0.0.1", 17890)) != errno.EPERM
with socket.socket() as other:
    assert other.connect_ex(("127.0.0.1", 17891)) == errno.EPERM
for family, target in [(socket.AF_INET, "192.0.2.1"), (socket.AF_INET6, "2001:db8::1")]:
    for port in (22, 53, 443, 5432):
        with socket.socket(family) as tcp:
            tcp.settimeout(1)
            assert tcp.connect_ex((target, port)) == errno.EPERM, (target, port)
        with socket.socket(family, socket.SOCK_DGRAM) as udp:
            try:
                udp.sendto(b"", (target, port))
            except PermissionError:
                pass
            else:
                raise AssertionError(f"direct UDP to {target}:{port} was allowed")
try:
    socket.getaddrinfo("example.com", 443)
except socket.gaierror:
    pass
else:
    raise AssertionError("system DNS answered")
# localhost берется из /etc/hosts и без DNS
assert {a[4][0] for a in socket.getaddrinfo("localhost", 80, type=socket.SOCK_STREAM)} >= {"127.0.0.1"}
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, socket.socket() as local, \
                socket.socket(socket.AF_UNIX) as unix:
            local.bind(("127.0.0.1", 0))
            local.listen()
            path = str(Path(tmp) / "fixture")
            unix.bind(path)
            unix.listen()
            cmd = [sys.executable, "-c", client, str(local.getsockname()[1]), path]
            subprocess.run(proxy.session_command(17890, cmd, claude=True, strict=True), check=True, timeout=10)

    def test_strict_claude_has_no_container_engine_socket_and_no_lsopen(self):
        client = """\
import errno, socket, subprocess, sys

with socket.socket(socket.AF_UNIX) as docker:
    assert docker.connect_ex(sys.argv[1]) == errno.EPERM, "docker socket"
with socket.socket(socket.AF_UNIX) as other:
    other.connect(sys.argv[2])
# LaunchServices закрыт: open не отдает ссылку браузеру вне песочницы
assert subprocess.run(["/usr/bin/open", "-g", "-u", "about:blank"], capture_output=True).returncode != 0
"""
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp, socket.socket(socket.AF_UNIX) as engine, \
                socket.socket(socket.AF_UNIX) as unix:
            os.makedirs(Path(tmp) / "engine" / "run")
            engine.bind(str(Path(tmp) / "engine" / "run" / "docker.sock"))
            engine.listen()
            unix.bind(str(Path(tmp) / "fixture"))
            unix.listen()
            cmd = [sys.executable, "-c", client, str(Path(tmp) / "engine" / "run" / "docker.sock"),
                   str(Path(tmp) / "fixture")]
            with patch.object(proxy_sandbox, "CONTAINER_SOCKETS", (str(Path(tmp) / "engine"),)):
                subprocess.run(proxy.session_command(17890, cmd, claude=True, strict=True), check=True, timeout=10)

    def test_preflight_passes_in_the_real_strict_sandbox(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(proxy, "STRICT_CHECK", f"{tmp}/check.json"):
            self.assertIsNone(proxy.strict_preflight(17890, dict(os.environ)))
            self.assertTrue(proxy.read_strict_check()["ok"])

    def test_strict_env_puts_ssh_wrappers_first_and_plain_env_drops_them(self):
        with patch.dict(os.environ, PATH="/usr/bin:/bin"):
            env = proxy.proxy_env(17890, claude=True, strict=True)
            self.assertEqual(env["MNRH_PROXY_STRICT"], "1")
            self.assertEqual(env["PATH"].split(":")[0], proxy.STRICT_BIN)
            self.assertTrue(os.access(os.path.join(proxy.STRICT_BIN, "ssh"), os.X_OK))
            os.environ.update(PATH=env["PATH"], MNRH_PROXY_STRICT="1")
            plain = proxy.proxy_env(17890, claude=True)
            self.assertNotIn("MNRH_PROXY_STRICT", plain)
            self.assertEqual(plain["PATH"], "/usr/bin:/bin")

    def test_ssh_wrapper_goes_through_socks_only_in_a_strict_session(self):
        ssh = os.path.join(proxy.STRICT_BIN, "ssh")
        base = {"PATH": "/usr/bin:/bin", "HOME": os.environ.get("HOME", "/tmp")}

        def proxy_command(env):
            out = subprocess.run([ssh, "-G", "example.com"], env={**base, **env}, capture_output=True, text=True,
                                 check=True).stdout
            return [line for line in out.splitlines() if line.startswith("proxycommand ")]

        self.assertEqual(proxy_command({"MNRH_PROXY_STRICT": "1", "MNRH_PROXY": "17890"}),
                         ["proxycommand /usr/bin/nc -X 5 -x 127.0.0.1:17890 %h %p"])
        for env in ({"MNRH_PROXY": "17890"}, {"MNRH_PROXY_STRICT": "1", "MNRH_PROXY": "1;touch x"}):
            self.assertNotIn("127.0.0.1:17890", "".join(proxy_command(env)))

    def test_session_and_children_remain_restricted_after_disconnect(self):
        with tempfile.TemporaryDirectory() as tmp, socket.socket() as upstream, socket.socket() as origin:
            for listener in (upstream, origin):
                listener.bind(("127.0.0.1", 0))
                listener.listen()
                listener.settimeout(5)
            proxy_port, origin_port = upstream.getsockname()[1], origin.getsockname()[1]
            requests = []

            def serve_once():
                conn, _ = upstream.accept()
                with conn:
                    requests.append(conn.recv(4096).splitlines()[0])
                    upstream.close()
                    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nproxied")

            server = threading.Thread(target=serve_once, daemon=True)
            server.start()
            client = Path(tmp) / "client.py"
            client.write_text("""\
import errno, os, socket, subprocess, sys

origin = int(sys.argv[1])
url = f"http://127.0.0.1:{origin}/fixture"
curl = ["/usr/bin/curl", "-q", "-fs", "--max-time", "2", url]
assert subprocess.check_output(curl) == b"proxied"
assert subprocess.run(curl).returncode != 0
assert subprocess.run([*curl, "--noproxy", "*"]).returncode != 0
with socket.socket() as direct:
    assert direct.connect_ex(("127.0.0.1", origin)) == errno.EPERM
with socket.socket(socket.AF_INET6) as direct:
    assert direct.connect_ex(("::1", origin)) == errno.EPERM
with socket.socket(type=socket.SOCK_DGRAM) as udp:
    try:
        udp.sendto(b"fixture", ("127.0.0.1", origin))
    except PermissionError:
        pass
    else:
        sys.exit("UDP was allowed")
""")
            signals = (signal.SIGINT, signal.SIGQUIT, signal.SIGTERM, signal.SIGHUP)
            for sig in signals:
                self.addCleanup(signal.signal, sig, signal.getsignal(sig))
            with patch.multiple(proxy, STATE=tmp, LOCK=tmp + "/lock", HOLDERS=tmp + "/holders",
                                EXIT=tmp + "/exit", PAGE=tmp + "/page"), \
                    patch.object(proxy, "configured", return_value=True), \
                    patch.object(proxy, "port", return_value=proxy_port), \
                    patch.object(proxy, "start"), patch.object(proxy, "stop"), \
                    patch.object(proxy, "ensure_watch"), \
                    patch.object(proxy, "in_session", return_value=False), \
                    patch.dict(os.environ, NO_PROXY="*", no_proxy="*"):
                self.assertEqual(proxy.run([sys.executable, str(client), str(origin_port)]), 0)
            server.join(timeout=5)
            self.assertEqual(requests, [f"GET http://127.0.0.1:{origin_port}/fixture HTTP/1.1".encode()])
            origin.settimeout(0.1)
            with self.assertRaises(socket.timeout):
                origin.accept()
            with socket.create_connection(("127.0.0.1", origin_port), timeout=1):
                connection, _ = origin.accept()
                connection.close()

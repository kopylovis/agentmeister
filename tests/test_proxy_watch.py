import http.server
import json
import os
import re
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import MagicMock, patch

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import proxy as p  # noqa: E402

SERVER = "kz-server"


class WatchStep(unittest.TestCase):
    def test_healthy_does_nothing(self):
        self.assertEqual(p.watch_step({}, 100, "en0", "en0", SERVER), [])

    def test_no_network_waits(self):
        state = {"reject_since": 50}
        self.assertEqual(p.watch_step(state, 100, None, "en0", None), [])
        self.assertIsNone(state["reject_since"])

    def test_interface_change_repins(self):
        self.assertEqual(p.watch_step({}, 100, "en7", "en0", SERVER), ["repin", "healthcheck"])
        # VPN забрал маршрут по умолчанию: интерфейс из конфига надо убрать
        self.assertEqual(p.watch_step({}, 100, "utun4", "en0", SERVER), ["repin", "healthcheck"])
        self.assertEqual(p.watch_step({}, 100, "utun4", None, SERVER), [])

    def test_reject_checks_then_restarts_once(self):
        state = {}
        self.assertEqual(p.watch_step(state, 100, "en0", "en0", "REJECT"), ["healthcheck"])
        self.assertEqual(p.watch_step(state, 110, "en0", "en0", "REJECT"), [])
        self.assertEqual(p.watch_step(state, 100 + p.RESTART_AFTER, "en0", "en0", "REJECT"), ["restart"])
        # сервер и правда лежит: следующий перезапуск не раньше чем через RESTART_GAP
        t = 100 + p.RESTART_AFTER
        self.assertEqual(p.watch_step(state, t + 10, "en0", "en0", "REJECT"), ["healthcheck"])
        self.assertEqual(p.watch_step(state, t + 10 + p.RESTART_AFTER, "en0", "en0", "REJECT"), [])
        self.assertEqual(p.watch_step(state, t + p.RESTART_GAP + 20, "en0", "en0", "REJECT"), ["restart"])

    def test_recovery_resets(self):
        state = {}
        p.watch_step(state, 100, "en0", "en0", "REJECT")
        self.assertEqual(p.watch_step(state, 110, "en0", "en0", SERVER), [])
        self.assertIsNone(state["reject_since"])


class CountryOnRestart(unittest.TestCase):
    """Сервер недоступен, сторож перезапускает mihomo, а выход проверить нельзя: mihomo должен остаться."""

    def start(self, strict, held=()):
        tmp = tempfile.mkdtemp()
        calls = {"n": 0}

        def listening(_port):
            calls["n"] += 1
            return calls["n"] > 1  # первый раз порт свободен, потом mihomo на нем

        proc = MagicMock()
        proc.pid = 4242
        proc.poll.return_value = None
        files = {name: os.path.join(tmp, name.lower()) for name in ("PIDFILE", "LOG", "EXIT", "PAGE", "CONFIG")}
        with open(files["CONFIG"], "w") as f:
            f.write("rules:\n  - MATCH,GATE\n")  # конфиг с воротами: start не пересобирает его
        stop = MagicMock()
        with patch.multiple(p, STATE=tmp, **files), patch.object(p, "read_pid", return_value=None), \
                patch.object(p, "listening", side_effect=listening), patch.object(p, "port", return_value=17890), \
                patch.object(p, "pin_config"), patch.object(p, "refresh_subscription"), \
                patch.object(p, "pin_hosts"), patch.object(p, "mihomo_bin", return_value="/bin/mihomo"), \
                patch.object(p.subprocess, "Popen", return_value=proc), \
                patch.object(p.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "204", "")), \
                patch.object(p, "trace", return_value=None), patch.object(p, "active_node", return_value=(None, None)), \
                patch.object(p, "setting", return_value="KZ"), patch.object(p, "stop", stop), \
                patch.object(p, "in_session", return_value=False), \
                patch.object(p, "holders", return_value=list(held)):
            try:
                return p.start(strict=strict), stop
            except p.ProxyError as e:
                return e, stop

    def test_session_launch_still_refuses_the_wrong_country(self):
        result, stop = self.start(strict=True)
        self.assertIsInstance(result, p.ProxyError)
        stop.assert_called_once()

    def test_refusal_keeps_mihomo_for_sessions_that_hold_it(self):
        result, stop = self.start(strict=True, held=[4321])
        self.assertIsInstance(result, p.ProxyError)
        stop.assert_not_called()

    def test_restart_keeps_mihomo_running(self):
        result, stop = self.start(strict=False)
        self.assertIn("KZ", result)
        stop.assert_not_called()

    def test_restart_mihomo_is_not_strict(self):
        with patch.object(p, "stop"), patch.object(p, "start", return_value="выход через ?") as start:
            self.assertEqual(p.restart_mihomo(), "выход через ?")
        start.assert_called_once_with(strict=False)


class Revive(unittest.TestCase):
    def test_watcher_exits_after_the_last_session(self):
        with patch.object(p, "holders", return_value=[]), patch.object(p, "start") as start:
            self.assertFalse(p.revive({}, 100))
        start.assert_not_called()

    def test_mihomo_is_started_again_while_sessions_hold_it(self):
        state = {}
        with patch.object(p, "holders", return_value=[123]), patch.object(p, "read_pid", return_value=None), \
                patch.object(p, "watch_log"), patch.object(p, "start", side_effect=p.ProxyError("нет")) as start:
            self.assertTrue(p.revive(state, 100))
            self.assertTrue(p.revive(state, 110))  # не чаще REVIVE_GAP
            self.assertTrue(p.revive(state, 100 + p.REVIVE_GAP))
        self.assertEqual(start.call_count, 2)
        start.assert_called_with(strict=False)


class Abandoned(unittest.TestCase):
    """Последнюю сессию убили: снять запись и остановить mihomo некому, кроме сторожа."""

    def test_mihomo_without_sessions_is_stopped_after_a_pause(self):
        state = {}
        with patch.object(p, "holders", return_value=[]):
            self.assertFalse(p.abandoned(state, 100))
            self.assertFalse(p.abandoned(state, 99 + p.IDLE_STOP))
            self.assertTrue(p.abandoned(state, 100 + p.IDLE_STOP))
        with patch.object(p, "holders", return_value=[1]):
            self.assertFalse(p.abandoned(state, 101 + p.IDLE_STOP))
        with patch.object(p, "holders", return_value=[]):
            self.assertFalse(p.abandoned(state, 102 + p.IDLE_STOP))  # отсчет начался заново

    def test_session_outlives_its_killed_launcher(self):
        gone = subprocess.Popen(["/usr/bin/true"])
        gone.wait()
        with tempfile.TemporaryDirectory() as d, patch.object(p, "HOLDERS", d):
            mark = os.path.join(d, str(gone.pid))
            with open(mark, "w") as f:
                f.write(f"work\n\n{os.getpid()}")
            self.assertEqual(p.holders(), [gone.pid])
            self.assertEqual(p.held_subs(), {"work"})
            with open(mark, "w") as f:
                f.write("work")
            self.assertEqual(p.holders(), [])
            self.assertFalse(os.path.exists(mark))


class WatcherPid(unittest.TestCase):
    def alive(self, pid_text):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "watch.pid")
            with open(path, "w") as f:
                f.write(pid_text)
            with patch.object(p, "WATCH_PID", path):
                return p.watcher_alive()

    def ps(self, command):
        return patch.object(p.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, command, ""))

    def test_a_stale_pid_of_another_process_is_not_the_watcher(self):
        with self.ps("/Applications/Safari.app/Contents/MacOS/Safari\n"):
            self.assertFalse(self.alive(str(os.getpid())))
        with self.ps("/usr/bin/python3 /opt/other/proxy.py run\n"):
            self.assertFalse(self.alive(str(os.getpid())))
        self.assertFalse(self.alive("garbage"))
        self.assertFalse(self.alive("0"))

    def test_the_real_watcher_is_recognized(self):
        command = f"/usr/bin/python3 {p.__file__} watch\n"
        with self.ps(command):
            self.assertTrue(self.alive(str(os.getpid())))
        with patch.object(p.subprocess, "run", side_effect=PermissionError):
            self.assertTrue(self.alive(str(os.getpid())))  # ps не дали: как раньше, верим живому pid


class Mihomo(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    """Сокет управления mihomo: GET отдает answers[путь], PUT запоминает тело и отвечает 204 без тела."""
    daemon_threads = True

    def __init__(self, path, answers):
        self.asked, self.puts = [], []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(handler):
                self.asked.append(handler.path)
                body = json.dumps(answers.get(handler.path, {"message": "not found"})).encode()
                handler.send_response(200 if handler.path in answers else 404)
                handler.send_header("Content-Length", str(len(body)))
                handler.end_headers()
                handler.wfile.write(body)

            def do_PUT(handler):
                body = handler.rfile.read(int(handler.headers["Content-Length"]))
                self.puts.append((handler.path, handler.headers["Content-Type"], json.loads(body)))
                handler.send_response(204)
                handler.end_headers()

        super().__init__(path, Handler)


class Controller(unittest.TestCase):
    def setUp(self):
        # короткий путь: у сокета он не длиннее 104 байт
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.dir = tmp.name
        self.sock = os.path.join(tmp.name, "m.sock")
        patcher = patch.object(p, "SOCK", self.sock)
        patcher.start()
        self.addCleanup(patcher.stop)

    def serve(self, answers):
        server = Mihomo(self.sock, answers)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def test_answers_come_without_curl(self):
        server = self.serve({"/proxies/GATE": {"now": "VPS"}, "/list": ["a"]})
        with patch.object(p.subprocess, "run", side_effect=AssertionError("процесс")):
            self.assertEqual(p.mihomo_api("/proxies/GATE"), {"now": "VPS"})
            self.assertEqual(p.mihomo_api("/list"), {})  # не словарь
            self.assertEqual(p.mihomo_api("/nope"), {"message": "not found"})
            self.assertEqual(p.mihomo_api("/proxies/GATE", "PUT", {"name": "\U0001f1f0\U0001f1ff kz"}), {})
        self.assertEqual(server.puts, [("/proxies/GATE", "application/json", {"name": "\U0001f1f0\U0001f1ff kz"})])

    def test_no_mihomo_is_an_empty_answer(self):
        self.assertEqual(p.mihomo_api("/version"), {})
        with open(self.sock, "w"):
            pass
        self.assertEqual(p.mihomo_api("/version"), {})
        self.assertEqual(p.mihomo_api("/плохой путь"), {})

    def test_a_quiet_watcher_starts_no_processes(self):
        """Сторож смотрит на mihomo каждые две секунды: процесс (ps) нужен только новому pid."""
        server = self.serve({"/proxies/VPS": {"now": "kz-1"}, "/proxies/GATE": {"now": "VPS"},
                             "/providers/proxies/vps": {"proxies": [{"name": "kz-1", "alive": True}]}})
        with open(os.path.join(self.dir, "pid"), "w") as f:
            f.write(str(os.getpid()))
        steps = []

        class Enough(Exception):
            pass

        def sleep(_seconds):
            steps.append(1)
            if len(steps) > 5:
                raise Enough

        ps = MagicMock(return_value=subprocess.CompletedProcess([], 0, "/opt/bin/mihomo\n", ""))
        files = {name: os.path.join(self.dir, name.lower()) for name in ("WATCH_PID", "WATCH_LOG", "EXIT", "PAGE")}
        with patch.multiple(p, PIDFILE=os.path.join(self.dir, "pid"), STATE=self.dir, CONF_DIR=self.dir, **files), \
                patch.object(p, "listening", return_value=True), patch.object(p, "holders", return_value=[1]), \
                patch.object(p, "held_subs", return_value={None}), patch.object(p, "kernel_route", return_value="en0"), \
                patch.object(p, "pinned_interface", return_value="en0"), patch.object(p, "sub_country", return_value=None), \
                patch.object(p.Guard, "probe_exit", return_value="KZ"), patch.object(p.time, "sleep", sleep), \
                patch.object(p.subprocess, "run", ps), patch.object(p.subprocess, "Popen", side_effect=AssertionError):
            with self.assertRaises(Enough):
                p.watch()
        self.assertEqual(ps.call_count, 1)
        self.assertEqual(ps.call_args[0][0][0], "ps")
        # один ответ про группу на шаг: и проверке страны, и поиску мертвых подписок
        self.assertEqual(server.asked.count("/proxies/VPS"), 5)


class Pid(unittest.TestCase):
    def test_known_pid_is_checked_without_ps(self):
        gone = subprocess.Popen(["/usr/bin/true"])
        gone.wait()
        with tempfile.TemporaryDirectory() as d, patch.object(p, "PIDFILE", os.path.join(d, "pid")), \
                patch.object(p, "read_pid", return_value=77) as ps:
            for text, known, answer, asked in ((os.getpid(), os.getpid(), os.getpid(), 0), (os.getpid(), None, 77, 1),
                                               (os.getpid(), 5, 77, 1), (gone.pid, gone.pid, 77, 1)):
                with open(p.PIDFILE, "w") as f:
                    f.write(str(text))
                ps.reset_mock()
                self.assertEqual(p.current_pid(known), answer)
                self.assertEqual(ps.call_count, asked)


class Route(unittest.TestCase):
    def test_kernel_answers_like_the_route_command(self):
        out = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True).stdout
        found = re.search(r"interface:\s*(\S+)", out)
        self.assertEqual(p.kernel_route(), found.group(1) if found else "")

    def test_the_command_is_the_fallback(self):
        answer = subprocess.CompletedProcess([], 0, "   route to: default\n  interface: en7\n", "")
        with patch.object(p.subprocess, "run", return_value=answer) as run:
            with patch.object(p, "kernel_route", side_effect=OSError(22, "")):
                self.assertEqual(p.default_route(), "en7")
            with patch.object(p, "kernel_route", return_value=""):
                self.assertIsNone(p.default_route())
        self.assertEqual(run.call_count, 1)


if __name__ == "__main__":
    unittest.main()

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "libexec/agentmeister/lib"))
import claude_open
import tab_open


TAB = "0b9b2a4e-1c55-4d3a-9a51-8c1f3b0f7a10"


class FakeApp:
    """Приложение, которое забирает запрос из APP_OPEN_DIR и через delay отвечает answer."""

    def __init__(self, folder, answer, delay=0.0):
        self.folder, self.answer, self.delay, self.seen = folder, answer, delay, []
        self.thread = threading.Thread(target=self.run)
        self.thread.start()

    def run(self):
        for _ in range(200):
            names = [n for n in os.listdir(self.folder) if n.endswith(".json") and not n.endswith(".reply.json")]
            if names:
                path = os.path.join(self.folder, names[0])
                with open(path) as f:
                    self.seen.append(json.load(f))
                os.remove(path)
                time.sleep(self.delay)
                with open(path[:-5] + ".reply.json", "w") as f:
                    json.dump(self.answer, f)
                return
            time.sleep(0.02)


class InApp(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)

    def call(self, fn, args, answer, delay=0.0, wait=0.3):
        app = FakeApp(self.dir, answer, delay)
        with patch.dict(os.environ, TERM_PROGRAM="Agentmeister", AGENTMEISTER_TAB=TAB, MNRH_PROXY="1234",
                        AGENTMEISTER_ASKS_HOST=""), \
                patch.object(claude_open, "APP_OPEN_DIR", self.dir), patch.object(claude_open, "APP_WAIT", wait), \
                patch.object(claude_open, "project_dirs", return_value=("/tmp", [])), \
                patch.object(claude_open.subprocess, "run") as run:
            result = fn({"path": "/tmp/project", **args}, "agentmeister")
        app.thread.join()
        run.assert_not_called()
        return result, app.seen

    def test_codex_takes_the_default_route(self):
        (text, bad), seen = self.call(tab_open.open_codex, {"prompt": "сделай", "mode": "normal"},
                                      {"ok": True, "tab": "x", "agent": "codex", "route": "vps:home"})
        self.assertFalse(bad)
        self.assertEqual(seen[0]["agent"], "codex")
        # папка в cwd: старое приложение без path отклонит запрос, а не откроет Claude
        self.assertEqual(seen[0]["cwd"], "/tmp/project")
        self.assertNotIn("path", seen[0])
        self.assertNotIn("route", seen[0])
        self.assertFalse(seen[0]["awake"])
        self.assertEqual(seen[0]["prompt"], "сделай")
        self.assertIn("Codex", text)
        self.assertIn("home", text)

    def test_codex_has_no_route_argument(self):
        self.assertNotIn("route", tab_open.CODEX_TOOL["inputSchema"]["properties"])
        self.assertIn("route", tab_open.TERMINAL_TOOL["inputSchema"]["properties"])

    def test_old_app_refusal_says_to_update(self):
        (text, bad), _ = self.call(tab_open.open_codex, {}, {"ok": False, "error": "bad request"})
        self.assertTrue(bad)
        self.assertIn("обнови", text)

    def test_terminal_route_goes_to_the_app(self):
        for route, key in (("direct", "direct"), ("proxy", "vps"), ("home", "vps:home"), ("vps:home", "vps:home")):
            with self.subTest(route=route):
                (_, bad), seen = self.call(tab_open.open_terminal, {"route": route},
                                           {"ok": True, "tab": "x", "agent": "terminal", "route": key})
                self.assertFalse(bad)
                self.assertEqual(seen[0]["agent"], "terminal")
                self.assertEqual(seen[0]["route"], key)
                self.assertNotIn("prompt", seen[0])

    def test_terminal_default_route_is_left_to_the_app(self):
        (_, bad), seen = self.call(tab_open.open_terminal, {}, {"ok": True, "tab": "x", "route": "direct"})
        self.assertFalse(bad)
        self.assertNotIn("route", seen[0])

    def test_terminal_waits_for_the_user_to_confirm(self):
        # приложение взяло запрос и ответило позже APP_WAIT: ждем решения пользователя
        (text, bad), _ = self.call(tab_open.open_terminal, {"route": "direct"},
                                   {"ok": False, "error": "the user declined a direct terminal"}, delay=0.6)
        self.assertTrue(bad)
        self.assertIn("declined", text)

    def test_terminal_without_an_answer_in_time(self):
        with patch.object(tab_open, "CONFIRM_WAIT", 0.2):
            (text, bad), _ = self.call(tab_open.open_terminal, {"route": "direct"}, {"ok": True}, delay=1.0)
        self.assertTrue(bad)
        self.assertIn("не дождался", text)

    def test_bad_route_is_refused(self):
        with patch.object(claude_open, "project_dirs", return_value=("/tmp", [])):
            text, bad = tab_open.open_terminal({"path": "/tmp/project", "route": "Bad Route"}, "agentmeister")
        self.assertTrue(bad)
        self.assertIn("Bad Route", text)


class InTerminal(unittest.TestCase):
    def launch(self, fn, args, env):
        ok = subprocess.CompletedProcess([], 0, "/dev/ttys001\n", "")
        with patch.dict(os.environ, TERM_PROGRAM="iTerm.app", **env), \
                patch.object(claude_open, "iterm_installed", return_value=True), \
                patch.object(claude_open, "project_dirs", return_value=("/tmp", [])), \
                patch.object(tab_open, "subscriptions", return_value=["home", "work"]), \
                patch.object(claude_open.subprocess, "run", return_value=ok) as run:
            for name in ("MNRH_PROXY", "MNRH_PROXY_SUB"):
                if name not in env:
                    os.environ.pop(name, None)
            result = fn({"path": "/tmp/project", **args}, "agentmeister")
        return result, run.call_args.args[0][-2] if run.called else None

    def test_codex_follows_this_session(self):
        (text, bad), line = self.launch(tab_open.open_codex, {"prompt": "-x", "mode": "caffeinate"},
                                        {"MNRH_PROXY": "1", "MNRH_PROXY_SUB": "home"})
        self.assertFalse(bad)
        self.assertIn("--harness codex /tmp/project -k --proxy=home --new -- -- -x", line)

    def test_direct_codex_from_a_direct_session(self):
        (_, bad), line = self.launch(tab_open.open_codex, {"mode": "normal"}, {})
        self.assertFalse(bad)
        self.assertTrue(line.startswith("agentmeister --harness codex /tmp/project -n -d --new"))

    def test_terminal_opens_only_in_the_app(self):
        (text, bad), line = self.launch(tab_open.open_terminal, {"route": "direct"}, {"MNRH_PROXY": "1"})
        self.assertTrue(bad)
        self.assertIsNone(line)
        self.assertIn("Agentmeister", text)

    def test_failed_launch_gives_the_command(self):
        denied = subprocess.CompletedProcess([], 1, "", "A privilege violation occurred. (-10004)")
        with patch.dict(os.environ, TERM_PROGRAM="iTerm.app", MNRH_PROXY="1"), \
                patch.object(claude_open, "project_dirs", return_value=("/tmp", [])), \
                patch.object(claude_open.subprocess, "run", return_value=denied):
            text, bad = tab_open.open_codex({"path": "/tmp/project"}, "agentmeister")
        self.assertTrue(bad)
        self.assertIn("⌘T", text)
        self.assertIn("--harness codex", text)


class Choices(unittest.TestCase):
    def test_lists_without_project(self):
        with patch.object(claude_open, "project_dirs", return_value=("/tmp", [])), \
                patch.object(tab_open, "subscriptions", return_value=["home"]):
            codex, bad = tab_open.open_codex({}, "agentmeister")
            self.assertFalse(bad)
            self.assertIn("open_codex", codex)
            terminal, bad = tab_open.open_terminal({}, "agentmeister")
            self.assertFalse(bad)
            self.assertIn("open_terminal", terminal)
            self.assertIn("home", terminal)


if __name__ == "__main__":
    unittest.main()

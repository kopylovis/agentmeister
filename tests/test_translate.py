import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import translate as t  # noqa: E402


class Skip(unittest.TestCase):
    def test_sent(self):
        for text in ("Исправь баг в src/main.py", "добавь тест для `make test`", "コードを直して",
                     "коммит 3f2a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a", "сессия 01a213dd-cc02-7e01-b76a-74e03f6db7d6",
                     "путь src/Components/MyViewController2Something/File.swift"):
            self.assertIsNone(t.skip_reason(text), text)

    def test_not_sent(self):
        cases = {
            "": "пусто",
            "fix the failing test": "без нелатинских букв",
            "Grüße aus München": "без нелатинских букв",
            "/humanize on": "слэш-команда",
            "а" * (t.MAX_CHARS + 1): "длиннее",
        }
        for text, reason in cases.items():
            self.assertIn(reason, t.skip_reason(text), text[:30])

    def test_secrets(self):
        cases = [
            "вот ключ sk-or-v1-0123456789abcdef0123456789abcdef",
            "подписка vless://8f1c@example.com:443?security=reality",
            "сервер hysteria2://pass@host:8443",
            "зайди на https://user:p4ssw0rd@example.com/admin",
            "ссылка https://example.com/api?token=abcdef123456",
            "токен ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123",
            "ключ AKIAABCDEFGHIJKLMNOP",
            "бот 123456789:AAEhBP0av28Ab1cDEfGhIjKlMnOpQrStUvW",
            "токен eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "поставь password=hunter2hunter2",
            "заголовок Authorization: Bearer abcdefghijklmnop1234",
            "ключ -----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n",
            "подписка https://sub.example.com/sub/aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY",
        ]
        for text in cases:
            reason = t.skip_reason(text)
            self.assertIsNotNone(reason, text)
            self.assertIn("секрет", reason, text)


class Hook(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.mkdtemp()
        self.log = os.path.join(tmp, "translate.log")
        patches = [mock.patch.object(t, "LOG", self.log), mock.patch.object(t, "enabled", lambda: True),
                   mock.patch.object(t, "fallback", lambda: None), mock.patch.object(t, "provider", lambda: "openrouter")]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def run_hook(self, payload, result=None, error=None):
        calls = []

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            calls.append(text)
            if error:
                raise error
            return result

        out = io.StringIO()
        with mock.patch.object(t, "translate", fake), mock.patch("sys.stdin", io.StringIO(payload)), \
                mock.patch("sys.stdout", out):
            self.assertEqual(t.hook(), 0)
        return out.getvalue(), calls

    def log_text(self):
        try:
            return open(self.log).read()
        except FileNotFoundError:
            return ""

    def event(self, prompt):
        return json.dumps({"hook_event_name": "UserPromptSubmit", "session_id": "abcdef12-0000", "prompt": prompt})

    def test_agent_of_ask_and_review_is_not_translated(self):
        with mock.patch.dict(os.environ, {"MNRH_CHILD": "1"}):
            self.assertEqual(self.run_hook(self.event("проверь дифф"), ("check the diff", {})), ("", []))

    def test_translates(self):
        out, calls = self.run_hook(self.event("Исправь баг"), result="Fix the bug")
        self.assertEqual(calls, ["Исправь баг"])
        data = json.loads(out)
        ctx = data["hookSpecificOutput"]["additionalContext"]
        self.assertEqual(data["hookSpecificOutput"]["hookEventName"], "UserPromptSubmit")
        self.assertIn("Fix the bug", ctx)
        self.assertIn("original wording wins", ctx)
        self.assertIn("переведен", self.log_text())
        self.assertNotIn("Исправь", self.log_text())

    def test_english_not_sent(self):
        out, calls = self.run_hook(self.event("fix the bug"), result="x")
        self.assertEqual((out, calls), ("", []))
        self.assertEqual(self.log_text(), "")

    def test_secret_not_sent_and_logged_without_text(self):
        prompt = "вот ключ sk-or-v1-0123456789abcdef0123456789abcdef"
        out, calls = self.run_hook(self.event(prompt), result="x")
        self.assertEqual((out, calls), ("", []))
        self.assertIn("похоже на секрет", self.log_text())
        self.assertNotIn("sk-or", self.log_text())

    def test_failure_passes_through(self):
        out, calls = self.run_hook(self.event("Исправь баг"), error=RuntimeError("HTTP 401"))
        self.assertEqual(out, "")
        self.assertEqual(len(calls), 1)
        self.assertIn("ошибка", self.log_text())

    def test_same_text_not_injected(self):
        out, _ = self.run_hook(self.event("Привет"), result="  Привет ")
        self.assertEqual(out, "")

    def test_junk_and_off(self):
        self.assertEqual(self.run_hook("junk")[0], "")
        self.assertEqual(self.run_hook("[1]")[0], "")
        with mock.patch.object(t, "enabled", lambda: False):
            out, calls = self.run_hook(self.event("Исправь баг"), result="Fix")
        self.assertEqual((out, calls), ("", []))


class Editor(unittest.TestCase):
    TAB = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"

    def setUp(self):
        tmp = tempfile.mkdtemp()
        self.dir = os.path.join(tmp, "edit")
        os.makedirs(self.dir)
        self.file = os.path.join(tmp, "claude-prompt.md")
        self.execs = []
        patches = [mock.patch.object(t, "EDIT_DIR", self.dir), mock.patch.object(t, "LOG", os.path.join(tmp, "log")),
                   mock.patch.object(t, "app_tab", lambda: self.TAB), mock.patch.object(t, "fallback", lambda: None),
                   mock.patch.object(t, "provider", lambda: "openrouter"), mock.patch.object(t, "model", lambda name=None: "m"),
                   mock.patch.object(t.os, "execv", lambda *a: self.execs.append(a))]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)

    def edit(self, text, result="", request=True, delay=0, cancel_after=None):
        with open(self.file, "w") as f:
            f.write(text)
        if request:
            open(os.path.join(self.dir, f"edit-{self.TAB}.json"), "w").close()

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            time.sleep(delay)
            return result

        if cancel_after is not None:
            threading.Timer(cancel_after, lambda: open(os.path.join(self.dir, f"edit-{self.TAB}.cancel"), "w").close()).start()
        with mock.patch.object(t, "translate", fake):
            t.editor_main([self.file])
        with open(self.file) as f:
            out = f.read()
        try:
            with open(os.path.join(self.dir, f"edit-{self.TAB}.status.json")) as f:
                status = json.load(f)
        except FileNotFoundError:
            status = None
        return out, status

    def test_translates_in_place_with_images_and_reply_language(self):
        out, status = self.edit("Посмотри на [Image #1] и исправь отступ\n", "Look at [Image #1] and fix the padding")
        self.assertEqual(out, "Look at [Image #1] and fix the padding\n\n(Reply in Russian.)\n")
        self.assertEqual((status["state"], status["ok"]), ("done", True))
        self.assertEqual(status["english"], "Look at [Image #1] and fix the padding\n\n(Reply in Russian.)")
        self.assertEqual(self.execs, [])
        self.assertFalse(os.path.exists(os.path.join(self.dir, f"edit-{self.TAB}.json")))

    def test_context_of_the_editor_is_not_translated(self):
        out, status = self.edit(EditWindow.CONTEXT + "Исправь баг\n", "Fix the bug")
        self.assertEqual(out, "Fix the bug\n\n(Reply in Russian.)\n")
        self.assertTrue(status["ok"])

    def test_without_request_opens_own_editor(self):
        with mock.patch.dict(os.environ, {"AGENTMEISTER_EDITOR": "nano -w"}):
            out, status = self.edit("Привет\n", "Hi", request=False)
        self.assertEqual(out, "Привет\n")
        self.assertIsNone(status)
        self.assertEqual(self.execs[0][1][:3], ["/bin/sh", "-c", 'nano -w "$@"'])
        self.assertEqual(self.execs[0][1][-1], self.file)

    def test_stale_request_opens_own_editor(self):
        req = os.path.join(self.dir, f"edit-{self.TAB}.json")
        open(req, "w").close()
        os.utime(req, (time.time() - 60, time.time() - 60))
        self.edit("Привет\n", "Hi", request=False)
        self.assertEqual(len(self.execs), 1)

    def test_lost_image_keeps_original(self):
        out, status = self.edit("Посмотри на [Image #1]\n", "Look at the picture")
        self.assertEqual(out, "Посмотри на [Image #1]\n")
        self.assertFalse(status["ok"])
        self.assertIn("картинки", status["error"])

    def test_cancel_keeps_original(self):
        out, status = self.edit("Исправь баг\n", "Fix the bug", delay=0.5, cancel_after=0.1)
        self.assertEqual(out, "Исправь баг\n")
        self.assertTrue(status["cancelled"])

    def test_english_and_secrets_are_not_sent(self):
        out, status = self.edit("fix the bug\n", "x")
        self.assertEqual((out, status["ok"]), ("fix the bug\n", False))
        out, status = self.edit("ключ sk-or-v1-0123456789abcdef0123456789abcdef\n", "x")
        self.assertIn("секрет", status["error"])


class EditWindow(unittest.TestCase):
    TAB = Editor.TAB
    setUp = Editor.setUp
    CONTEXT = ("# \u2500\u2500\u2500 Claude's last response (for reference; removed on save) \u2500\u2500\u2500\n# Готово\n"
               "# \u2500\u2500\u2500 Write your reply below this line " + "\u2500" * 26 + "\n\n")

    def call(self, text, request):
        with open(self.file, "w") as f:
            f.write(text)
        with open(os.path.join(self.dir, f"edit-{self.TAB}.json"), "w") as f:
            json.dump(request, f)
        start = time.monotonic()
        t.editor_main([self.file])
        # агент ждет редактор, ничего не делая: заход должен быть мгновенным
        self.assertLess(time.monotonic() - start, 1)
        self.assertEqual(self.execs, [])
        with open(self.file) as f:
            out = f.read()
        with open(os.path.join(self.dir, f"edit-{self.TAB}.status.json")) as f:
            return out, json.load(f)

    def test_read_gives_the_input_without_the_last_response(self):
        text = "Посмотри лог\n\nERROR one\nERROR two"
        out, status = self.call(self.CONTEXT + text, {"mode": "read"})
        self.assertEqual(out, self.CONTEXT + text)
        self.assertEqual((status["state"], status["ok"], status["text"]), ("done", True, text))

    def test_write_replaces_an_unchanged_input(self):
        out, status = self.call(self.CONTEXT + "Привет", {"mode": "write", "original": "Привет", "text": "Привет, мир\n"})
        self.assertEqual(out, "Привет, мир\n")
        self.assertTrue(status["ok"])

    def test_forced_empty_write_clears_the_input(self):
        # ⌘A и Delete во вкладке Claude Code: весь ввод стирается одним заходом, без сверки. ⌘X берет прежний текст
        out, status = self.call(self.CONTEXT + "первая строка\nвторая", {"mode": "write", "text": "", "force": True})
        self.assertEqual((out, status["ok"], status["was"]), ("", True, "первая строка\nвторая"))

    def test_write_keeps_an_input_changed_meanwhile_unless_forced(self):
        request = {"mode": "write", "original": "Привет", "text": "Из окна"}
        out, status = self.call("Привет и еще", request)
        self.assertEqual(out, "Привет и еще")
        self.assertEqual((status["ok"], status["conflict"], status["text"]), (False, True, "Привет и еще"))
        out, status = self.call("Привет и еще", {**request, "force": True})
        self.assertEqual((out, status["ok"]), ("Из окна", True))


class Text(unittest.TestCase):
    def run_text(self, text, result):
        out = io.StringIO()
        with mock.patch.object(t, "translate", lambda *a, **k: result), mock.patch.object(t, "fallback", lambda: None), \
                mock.patch.object(t, "LOG", os.path.join(tempfile.mkdtemp(), "log")), \
                mock.patch("sys.stdin", io.StringIO(text)), mock.patch("sys.stdout", out):
            code = t.cmd_text()
        return code, out.getvalue()

    def test_translates_stdin(self):
        self.assertEqual(self.run_text("Исправь баг\n", "Fix the bug"), (0, "Fix the bug\n\n(Reply in Russian.)\n"))

    def test_english_is_refused(self):
        code, out = self.run_text("fix the bug\n", "x")
        self.assertEqual(code, 1)
        self.assertIn("без нелатинских букв", out)

    def route(self, route, text="Исправь баг\n", cli='cat; echo "-- $*"'):
        """cmd_text с маршрутом. Вместо agentmeister скрипт: печатает то, что пришло на stdin, и свои аргументы."""
        tmp = tempfile.mkdtemp()
        path = os.path.join(tmp, "agentmeister")
        with open(path, "w") as f:
            f.write("#!/bin/sh\n" + cli + "\n")
        os.chmod(path, 0o755)
        out, err, sent = io.StringIO(), io.StringIO(), []
        with mock.patch.object(t, "LOCAL_CLI", path), mock.patch.object(t, "translate_any", lambda *a: sent.append(a) or ("x", "m")), \
                mock.patch.object(t, "LOG", os.path.join(tmp, "log")), \
                mock.patch("sys.stdin", io.StringIO(text)), mock.patch("sys.stdout", out), mock.patch("sys.stderr", err):
            code = t.cmd_text(["--route", route])
        return code, out.getvalue().replace(path, "agentmeister"), sent

    def test_goes_through_the_proxy_of_the_session(self):
        self.assertEqual(self.route("vps"), (0, "Исправь баг-- proxy run --no-sandbox -- agentmeister translate text\n", []))
        self.assertEqual(self.route("vps:home"), (0, "Исправь баг-- proxy run --no-sandbox --via home -- agentmeister translate text\n", []))
        self.assertEqual(len(self.route("direct")[2]), 1)

    def test_never_goes_direct_when_the_proxy_fails(self):
        self.assertEqual(self.route("vps", cli="cat >/dev/null; echo 'proxy: не поднялся' >&2; exit 1"), (1, "proxy: не поднялся\n", []))
        # предупреждение при удаче к переводу не примешивается
        self.assertEqual(self.route("vps", cli="cat >/dev/null; echo warning >&2; echo Fix"), (0, "Fix\n", []))
        self.assertEqual(self.route("vpn"), (2, "", []))

    def test_nothing_starts_for_a_text_that_is_not_sent(self):
        code, out, _ = self.route("vps", text="fix the bug\n", cli="echo started")
        self.assertEqual(code, 1)
        self.assertIn("без нелатинских букв", out)


class Key(unittest.TestCase):
    def test_saved_with_600(self):
        tmp = tempfile.mkdtemp()
        path = os.path.join(tmp, "sub", "openrouter-key")
        conf = {}
        with mock.patch.object(t, "key_file", lambda name=None: path), \
                mock.patch.object(t, "read_config", lambda: conf), \
                mock.patch.object(t, "write_config", lambda **kw: conf.update(kw)), \
                mock.patch.dict(os.environ, {"OPENROUTER_API_KEY": ""}):
            self.assertIsNone(t.key_source())
            with mock.patch("sys.stdin", io.StringIO("sk-or-v1-abcdefabcdefabcdef\n")), \
                    mock.patch("sys.stdout", io.StringIO()):
                self.assertEqual(t.cmd_key([]), 0)
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            self.assertEqual(t.api_key(), "sk-or-v1-abcdefabcdefabcdef")
            self.assertEqual(t.key_source(), "file")
            with mock.patch("sys.stdin", io.StringIO("not a key with spaces\n")), \
                    mock.patch("sys.stderr", io.StringIO()):
                self.assertEqual(t.cmd_key([]), 2)
            with mock.patch("sys.stdout", io.StringIO()):
                self.assertEqual(t.cmd_key(["rm"]), 0)
            self.assertFalse(os.path.exists(path))


class Providers(unittest.TestCase):
    def test_key_picks_provider(self):
        self.assertEqual(t.key_provider("sk-or-v1-" + "a" * 64), "openrouter")
        self.assertEqual(t.key_provider("AIza" + "B" * 35), "google")
        self.assertEqual(t.key_provider("AQ.Ab8RN6" + "x" * 44), "google")
        self.assertIsNone(t.key_provider("hello world"))
        self.assertIsNone(t.key_provider("sk-ant-api03-" + "a" * 40))

    def test_google_key_is_a_secret(self):
        self.assertIn("секрет", t.skip_reason("вот ключ AQ.Ab8RN6" + "x" * 44))

    def test_fallback_after_timeout(self):
        calls = []

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            calls.append((name, timeout))
            if name == "google":
                raise TimeoutError("slow")
            return "Fix"

        with mock.patch.object(t, "translate", fake), mock.patch.object(t, "provider", lambda: "google"), \
                mock.patch.object(t, "RETRY_PAUSE", 0.01),                 mock.patch.object(t, "fallback", lambda: "openrouter"):
            self.assertEqual(t.translate_any("Почини"), ("Fix", "openrouter"))
        self.assertEqual([c[0] for c in calls], ["google", "openrouter"])
        self.assertLessEqual(calls[1][1], t.TIMEOUT)
        calls.clear()
        with mock.patch.object(t, "translate", fake), mock.patch.object(t, "provider", lambda: "google"), \
                mock.patch.object(t, "RETRY_PAUSE", 0.01),                 mock.patch.object(t, "fallback", lambda: None):
            with self.assertRaises(TimeoutError):
                t.translate_any("Почини")
        self.assertEqual([c[0] for c in calls], ["google"] * t.ATTEMPTS)

    def test_hung_request_is_hedged(self):
        hang = threading.Event()
        calls = []

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            calls.append(name)
            if len(calls) == 1:
                hang.wait(5)
                return "late"
            return "Fix"

        with mock.patch.object(t, "translate", fake), mock.patch.object(t, "provider", lambda: "google"), \
                mock.patch.object(t, "RETRY_PAUSE", 0.01),                 mock.patch.object(t, "fallback", lambda: None), mock.patch.object(t, "HEDGE", 0.05):
            begin = time.monotonic()
            self.assertEqual(t.translate_any("Почини"), ("Fix", "google"))
            self.assertLess(time.monotonic() - begin, 1)
        hang.set()
        self.assertEqual(calls, ["google", "google"])

    def test_provider_error_is_one_readable_line(self):
        google = '[{\n  "error": {\n    "code": 503,\n    "message": "This model is experiencing high demand.\\nTry again later.",\n    "status": "UNAVAILABLE"\n  }\n}\n]'
        self.assertEqual(t.provider_message(google), "This model is experiencing high demand. Try again later.")
        self.assertEqual(t.provider_message('{"error": {"message": "No auth credentials found", "code": 401}}'), "No auth credentials found")
        self.assertEqual(t.provider_message('{"error": "bad key"}'), "bad key")
        for odd in ("<html>\n  502 Bad Gateway</html>", "[]", "null", '{"error": {"message": null}}', ""):
            self.assertEqual(t.provider_message(odd), " ".join(odd.split()))
        self.assertEqual(len(t.provider_message("x" * 999)), 200)

    def test_overloaded_model_is_retried(self):
        calls = []

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            calls.append(name)
            if len(calls) < 3:
                raise t.HTTPFailure(503, "HTTP 503: high demand")
            return "Fix"

        with mock.patch.object(t, "translate", fake), mock.patch.object(t, "provider", lambda: "google"), \
                mock.patch.object(t, "RETRY_PAUSE", 0.01),                 mock.patch.object(t, "fallback", lambda: None):
            self.assertEqual(t.translate_any("Почини"), ("Fix", "google"))
        self.assertEqual(len(calls), 3)

    def test_bad_key_is_not_retried(self):
        calls = []

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            calls.append(name)
            raise t.HTTPFailure(401, "HTTP 401: bad key")

        with mock.patch.object(t, "translate", fake), mock.patch.object(t, "provider", lambda: "google"), \
                mock.patch.object(t, "RETRY_PAUSE", 0.01),                 mock.patch.object(t, "fallback", lambda: None):
            with self.assertRaises(t.HTTPFailure):
                t.translate_any("Почини")
        self.assertEqual(calls, ["google"])

    def test_nothing_answers_in_budget(self):
        hang = threading.Event()

        def fake(text, key=None, timeout=t.TIMEOUT, name=None):
            hang.wait(5)
            return "late"

        with mock.patch.object(t, "translate", fake), mock.patch.object(t, "provider", lambda: "google"), \
                mock.patch.object(t, "RETRY_PAUSE", 0.01),                 mock.patch.object(t, "fallback", lambda: None), mock.patch.object(t, "HEDGE", 0.05):
            begin = time.monotonic()
            with self.assertRaises(TimeoutError):
                t.translate_any("Почини", budget=1.3)
            self.assertLess(time.monotonic() - begin, 2)
        hang.set()


class Request(unittest.TestCase):
    def test_body_and_cutoff(self):
        sent = {}

        class Resp(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def fake_open(req, timeout):
            sent.update(json.loads(req.data), auth=req.get_header("Authorization"), timeout=timeout)
            return Resp(json.dumps({"choices": [{"finish_reason": finish, "message": {"content": " Fix it "}}]}).encode())

        finish = "stop"
        with mock.patch("urllib.request.urlopen", fake_open), mock.patch.object(t, "model", lambda name=None: "m/x"):
            self.assertEqual(t.translate("Почини", key="g", name="google"), "Fix it")
            self.assertEqual(sent["reasoning_effort"], "minimal")
            self.assertNotIn("reasoning", sent)
            sent.clear()
            self.assertEqual(t.translate("Почини", key="k", name="openrouter"), "Fix it")
            self.assertIn("reasoning", sent)
            self.assertEqual(sent["model"], "m/x")
            self.assertEqual(sent["auth"], "Bearer k")
            self.assertEqual(sent["messages"][1]["content"], "Почини")
            self.assertEqual(sent["timeout"], t.TIMEOUT)
            finish = "length"
            with self.assertRaises(RuntimeError):
                t.translate("Почини", key="k", name="openrouter")
        with mock.patch.object(t, "api_key", lambda name=None: ""):
            with self.assertRaises(RuntimeError):
                t.translate("Почини")


if __name__ == "__main__":
    unittest.main()

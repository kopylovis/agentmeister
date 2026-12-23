import io
import json
import os
import shlex
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import notify  # noqa: E402
import telegram  # noqa: E402
import telegram_approve as ta  # noqa: E402
from mnrhlib import HOOK_TIMEOUTS, HOOKS  # noqa: E402
import mnrhlib  # noqa: E402

# тесты сверяют русские тексты, а без lang в config язык берется из macOS
RU = mock.patch.object(mnrhlib, "lang", lambda: "ru")


def setUpModule():
    RU.start()


def tearDownModule():
    RU.stop()

SID = "11111111-2222-3333-4444-555555555555"
CHAT = "4242"


def payload(**over):
    p = {"session_id": SID, "hook_event_name": "PermissionRequest", "cwd": "/Users/x/Developer/app",
         "tool_name": "Bash", "tool_input": {"command": "rm -rf build", "description": "Remove build"}}
    p.update(over)
    return p


class FakeTelegram:
    """Подмена telegram.call: запоминает вызовы, на getUpdates отдает заранее заданные пачки."""

    def __init__(self, batches=None, user=CHAT, chat=CHAT, answer="y"):
        self.calls = []
        self.batches = list(batches or [])
        self.user, self.chat, self.answer = user, chat, answer
        self.sent = None

    def __call__(self, method, tok=None, wait=15, **params):
        self.calls.append((method, params))
        if method == "sendMessage":
            self.sent = params
            return {"message_id": 77}
        if method == "getUpdates":
            if "offset" in params or "allowed_updates" in params:
                return []
            if self.batches:
                return self.batches.pop(0)(self)
            return []
        return True

    def press(self, data=None, message_id=77, update_id=500):
        return [{"update_id": update_id, "callback_query": {
            "id": "cb1", "data": data or self.button(self.answer), "from": {"id": int(self.user)},
            "message": {"message_id": message_id, "chat": {"id": int(self.chat)}}}}]

    def button(self, answer):
        """callback_data кнопки из отправленного сообщения: y это «Разрешить», n «Отклонить»."""
        row = json.loads(self.sent["reply_markup"])["inline_keyboard"][0]
        return row[0 if answer == "y" else 1]["callback_data"]

    def rid(self):
        return self.button("y").split(":")[1]

    def methods(self):
        return [m for m, _ in self.calls]


class Base(unittest.TestCase):
    def setUp(self):
        # notify/approve внутри своей временной папки: рядом с ней хук пишет approve-trace.log
        self.root = tempfile.mkdtemp()
        self.dir = os.path.join(self.root, "approve")
        os.makedirs(self.dir)
        patches = [mock.patch.object(ta, "DIR", self.dir),
                   mock.patch.object(ta, "enabled", lambda: True),
                   mock.patch.object(ta, "session_title", lambda p: "Сессия"),
                   mock.patch.object(telegram, "chat", lambda: CHAT),
                   mock.patch.object(telegram, "token", lambda: "t"),
                   mock.patch.object(telegram, "away", lambda: True),
                   mock.patch.object(telegram, "plugin_token", lambda: ""),
                   mock.patch.object(ta.time, "sleep", lambda s: None),
                   # без приложения на Mac телефон запросов не ждет, что бы ни лежало в настоящей папке
                   mock.patch.object(ta.remote_approve, "phone_ready", lambda now=None: False),
                   # настоящий реестр сессий Claude Code тестам не нужен
                   mock.patch.object(ta, "session_status", lambda sid: None)]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(shutil.rmtree, self.root, True)

    def run_hook(self, p, fake):
        out = io.StringIO()
        with mock.patch.object(telegram, "call", fake):
            self.assertEqual(ta.hook(io.StringIO(json.dumps(p)), out), 0)
        return out.getvalue()


class Hook(Base):
    def test_allow_from_telegram(self):
        fake = FakeTelegram([lambda f: f.press()])
        out = json.loads(self.run_hook(payload(), fake))
        self.assertEqual(out["hookSpecificOutput"], {"hookEventName": "PermissionRequest",
                                                     "decision": {"behavior": "allow"}})
        self.assertIn("rm -rf build", fake.sent["text"])
        self.assertIn("<b>Claude Code: нужно разрешение</b>\n<i>app</i>", fake.sent["text"])
        self.assertIn("answerCallbackQuery", fake.methods())
        # прочитанное подтверждено, кнопки убраны, файлы ожидания стерты
        self.assertIn(("getUpdates", {"offset": 501, "timeout": 0}), fake.calls)
        edit = [p for m, p in fake.calls if m == "editMessageText"][0]
        self.assertIn("Разрешено", edit["text"])
        self.assertNotIn("reply_markup", edit)
        self.assertEqual(sorted(os.listdir(self.dir)), ["poll.lock", "updates.reset"])

    def test_polling_does_not_narrow_allowed_updates(self):
        for _ in range(2):
            fake = FakeTelegram([lambda f: f.press()])
            self.run_hook(payload(), fake)
            polls = [p for m, p in fake.calls if m == "getUpdates"]
            narrowing = [p for p in polls if p.get("allowed_updates") not in (None, "[]")]
            self.assertEqual(narrowing, [])
            resets = [p for p in polls if p.get("allowed_updates") == "[]"]
            self.assertEqual(len(resets), 1 if _ == 0 else 0)  # вернуть умолчание один раз

    def test_non_callback_updates_are_skipped(self):
        fake = FakeTelegram([lambda f: [{"update_id": 400, "message": {"text": "привет"}}] + f.press()])
        out = json.loads(self.run_hook(payload(), fake))
        self.assertEqual(out["hookSpecificOutput"]["decision"]["behavior"], "allow")

    def test_conflict_stops_polling(self):
        def conflict(f):
            raise telegram.TelegramConflict(telegram.CONFLICT)
        fake = FakeTelegram([conflict, lambda f: f.press()])
        with mock.patch.object(ta, "log_error") as log:
            self.assertEqual(self.run_hook(payload(), fake), "")
        self.assertIn("плагин Telegram", log.call_args.args[0])
        self.assertIn("другая программа", [p for m, p in fake.calls if m == "editMessageText"][0]["text"])
        self.assertEqual(len(fake.batches), 1)  # больше не опрашивал

    def test_deny(self):
        fake = FakeTelegram([lambda f: f.press()], answer="n")
        out = json.loads(self.run_hook(payload(), fake))
        self.assertEqual(out["hookSpecificOutput"]["decision"]["behavior"], "deny")
        self.assertTrue(out["hookSpecificOutput"]["decision"]["message"])

    def test_press_from_another_user_is_ignored(self):
        fake = FakeTelegram([lambda f: f.press()], user="999")
        with mock.patch.object(ta, "WAIT", 1.5):
            out = self.run_hook(payload(), fake)
        self.assertEqual(out, "")
        self.assertIn("Время вышло", [p for m, p in fake.calls if m == "editMessageText"][0]["text"])

    def test_press_in_another_chat_or_message_is_ignored(self):
        for fake in (FakeTelegram([lambda f: f.press()], chat="-100"),
                     FakeTelegram([lambda f: f.press(message_id=12)]),
                     FakeTelegram([lambda f: f.press(data="cm2:0123456789abcdef:" + "0" * 32)]),
                     FakeTelegram([lambda f: f.press(data=f"cm1:{f.rid()}:y")])):
            with mock.patch.object(ta, "WAIT", 1.5):
                self.assertEqual(self.run_hook(payload(), fake), "")

    def test_each_button_has_its_own_secret(self):
        fake = FakeTelegram([lambda f: f.press()])
        self.run_hook(payload(), fake)
        allow, deny = fake.button("y"), fake.button("n")
        self.assertRegex(allow, r"^cm2:[0-9a-f]{16}:[0-9a-f]{32}$")
        self.assertLessEqual(len(allow.encode()), 64)
        self.assertEqual(allow.split(":")[1], deny.split(":")[1])
        self.assertNotEqual(allow.split(":")[2], deny.split(":")[2])

    def test_forged_answer_file_is_ignored(self):
        """Программа из песочницы пишет «allow» в файл ответа: хук ему не верит и ждет нажатия."""
        def forge(f):
            rid = f.rid()
            for data in ({"answer": "allow"}, {"token": "0" * 32}, {"token": 5}):
                with open(ta.path(rid, "answer"), "w") as out:
                    json.dump(data, out)
                self.assertIsNone(ta.answer_of(rid, {"allow": "a" * 32, "deny": "b" * 32}))
            return []
        fake = FakeTelegram([forge, forge])
        with mock.patch.object(ta, "WAIT", 1.5):
            self.assertEqual(self.run_hook(payload(), fake), "")
        self.assertIn("Время вышло", [p for m, p in fake.calls if m == "editMessageText"][0]["text"])

    def test_deny_token_does_not_allow(self):
        """Жетон «Отклонить» из файла ответа не превращается в «Разрешить»."""
        fake = FakeTelegram([lambda f: f.press()], answer="n")
        out = json.loads(self.run_hook(payload(), fake))
        self.assertEqual(out["hookSpecificOutput"]["decision"]["behavior"], "deny")
        cb = [p for m, p in fake.calls if m == "answerCallbackQuery"][0]
        self.assertEqual(cb["text"], "Ответ принят")

    def test_user_back_at_mac(self):
        state = iter([True, True, False])
        fake = FakeTelegram()
        with mock.patch.object(telegram, "away", lambda: next(state)):
            self.assertEqual(self.run_hook(payload(), fake), "")
        self.assertIn("вернулся", [p for m, p in fake.calls if m == "editMessageText"][0]["text"])

    def test_network_error_keeps_waiting(self):
        def broken(f):
            raise telegram.TelegramError("нет связи")
        fake = FakeTelegram([broken, lambda f: f.press()])
        with mock.patch.object(ta, "log_error"):
            out = json.loads(self.run_hook(payload(), fake))
        self.assertEqual(out["hookSpecificOutput"]["decision"]["behavior"], "allow")

    def test_send_failure_falls_back(self):
        def fail(method, **kw):
            raise telegram.TelegramError("нет связи")
        with mock.patch.object(ta, "log_error"):
            self.assertEqual(self.run_hook(payload(), fail), "")


class Skips(Base):
    def assert_silent(self, p):
        fake = FakeTelegram()
        self.assertEqual(self.run_hook(p, fake), "")
        self.assertEqual(fake.calls, [])

    def test_off(self):
        with mock.patch.object(ta, "enabled", lambda: False):
            self.assert_silent(payload())

    def test_at_the_mac(self):
        with mock.patch.object(telegram, "away", lambda: False):
            self.assert_silent(payload())

    def test_no_bot(self):
        with mock.patch.object(telegram, "chat", lambda: ""):
            self.assert_silent(payload())

    def test_same_bot_as_telegram_plugin(self):
        with mock.patch.object(telegram, "plugin_token", lambda: "t"), mock.patch.object(ta, "log_error"):
            self.assert_silent(payload())

    def test_questions_and_plans(self):
        for tool in ("AskUserQuestion", "ExitPlanMode"):
            self.assert_silent(payload(tool_name=tool))

    def test_child_and_junk(self):
        with mock.patch.dict(os.environ, {"MNRH_CHILD": "1"}):
            self.assert_silent(payload())
        self.assert_silent(payload(session_id="x"))
        self.assert_silent(payload(hook_event_name="PreToolUse"))
        out = io.StringIO()
        self.assertEqual(ta.hook(io.StringIO("junk"), out), 0)
        self.assertEqual(out.getvalue(), "")


class Api(unittest.TestCase):
    def http_error(self, code, body):
        import urllib.error
        return urllib.error.HTTPError("https://api.telegram.org/botX/getUpdates", code, "x", {}, io.BytesIO(body))

    def test_409_is_reported_as_conflict(self):
        body = json.dumps({"ok": False, "error_code": 409,
                           "description": "Conflict: terminated by other getUpdates request"}).encode()
        for err in (self.http_error(409, body), self.http_error(409, b"<html>")):
            with mock.patch.object(telegram.urllib.request, "urlopen", side_effect=err), \
                    self.assertRaises(telegram.TelegramConflict) as ctx:
                telegram.call("getUpdates", "1:x", timeout=0)
            self.assertIn("плагин Telegram", str(ctx.exception))
        other = json.dumps({"ok": False, "error_code": 401, "description": "Unauthorized"}).encode()
        with mock.patch.object(telegram.urllib.request, "urlopen", side_effect=self.http_error(401, other)), \
                self.assertRaises(telegram.TelegramError) as ctx:
            telegram.call("getMe", "1:x")
        self.assertNotIsInstance(ctx.exception, telegram.TelegramConflict)

    def test_plugin_token_read_from_channel_env(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        with mock.patch.dict(os.environ, {"TELEGRAM_STATE_DIR": d}):
            self.assertEqual(telegram.plugin_token(), "")
            with open(os.path.join(d, ".env"), "w") as f:
                f.write("OTHER=1\nTELEGRAM_BOT_TOKEN=123456:abc\n")
            self.assertEqual(telegram.plugin_token(), "123456:abc")
            self.assertTrue(telegram.shares_plugin_bot("123456:abc"))
            self.assertFalse(telegram.shares_plugin_bot("999:zzz"))

    def test_wait_for_start_filters_client_side(self):
        calls = []
        batches = [[{"update_id": 1, "callback_query": {"id": "c"}},
                    {"update_id": 2, "message": {"text": "/start c0de", "chat": {"id": 5, "type": "private"},
                                                 "from": {"id": 5}}}]]

        def fake(method, tok=None, wait=15, **params):
            calls.append(params)
            if "allowed_updates" in params or "offset" in params and params.get("timeout") == 0:
                return []
            return batches.pop(0) if batches else []
        with mock.patch.object(telegram, "call", fake):
            self.assertEqual(telegram.wait_for_start("1:x", "c0de", seconds=5)["id"], 5)
        self.assertEqual(calls[0].get("allowed_updates"), "[]")
        self.assertTrue(all("allowed_updates" not in p for p in calls[1:]))

    def test_wait_for_start_needs_one_time_code(self):
        def start(uid, text, kind="private", sender=None):
            return {"update_id": uid, "message": {"text": text, "chat": {"id": uid, "type": kind, "first_name": "Eve",
                                                                         "username": "eve"},
                                                  "from": {"id": sender or uid}}}
        batches = [[start(10, "/start"), start(11, "/start wrong"), start(12, "/start c0de", kind="group"),
                    start(13, "/start c0de", sender=99), start(14, "/start c0de")]]

        def fake(method, tok=None, wait=15, **params):
            if "allowed_updates" in params or params.get("timeout") == 0:
                return []
            return batches.pop(0) if batches else []
        out = io.StringIO()
        with mock.patch.object(telegram, "call", fake), mock.patch("sys.stdout", out):
            self.assertEqual(telegram.wait_for_start("1:x", "c0de", seconds=5)["id"], 14)
        self.assertIn("Eve @eve", out.getvalue())
        with mock.patch.object(telegram, "call", lambda *a, **k: []), \
                mock.patch.object(telegram.time, "time", side_effect=[0, 0, 10]):
            self.assertIsNone(telegram.wait_for_start("1:x", "c0de", seconds=5))

    def test_setup_links_with_code_and_saves_only_matching_chat(self):
        tok = "123456:" + "a" * 35
        opened, saved = [], {}
        with mock.patch.object(telegram, "read_token", lambda stdin=False: tok), \
                mock.patch.object(telegram, "call", lambda *a, **k: {"username": "bot"}), \
                mock.patch.object(telegram, "plugin_token", lambda: ""), \
                mock.patch.object(telegram, "save_token"), \
                mock.patch.object(telegram.subprocess, "run", lambda args, **k: opened.append(args)), \
                mock.patch.object(telegram, "wait_for_start",
                                  lambda t, code: {"id": 7, "first_name": "Me"} if opened[0][1].endswith(
                                      "?start=" + code) else None), \
                mock.patch.object(telegram, "write_config", lambda **kw: saved.update(kw)), \
                mock.patch.object(telegram, "write_switches", lambda **kw: saved.update(kw)), \
                mock.patch.object(telegram, "away_after", lambda: 120), \
                mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(telegram.setup(), 0)
        self.assertEqual(saved["telegram_chat"], "7")

    def test_setup_warns_about_plugin_bot(self):
        tok = "123456:" + "a" * 35
        out = io.StringIO()
        with mock.patch.object(telegram, "read_token", lambda stdin=False: tok), \
                mock.patch.object(telegram, "call", lambda *a, **k: {"username": "bot"}), \
                mock.patch.object(telegram, "plugin_token", lambda: tok), \
                mock.patch.object(telegram, "save_token") as save, \
                mock.patch.object(telegram, "write_switches"), \
                mock.patch.object(telegram.sys, "stdin", io.StringIO("")), \
                mock.patch("sys.stdout", out):
            self.assertEqual(telegram.setup(), telegram.SHARED_BOT)
        save.assert_not_called()
        self.assertIn("плагине Telegram", out.getvalue())


class Render(unittest.TestCase):
    def test_secrets_hidden(self):
        body, _, _ = ta.render("Bash", {"command": "curl -H 'Authorization: Bearer abcdef123' "
                                                  "https://u:hunter22@x.io?token=s3cr3tvalue"})
        for secret in ("abcdef123", "hunter22", "s3cr3tvalue"):
            self.assertNotIn(secret, body)

    def test_real_keys_stay_hidden(self):
        """Ключ скрыт, и запрос помечен как показанный не целиком."""
        for command, secret in (("vercel deploy --token abcd1234efgh", "abcd1234efgh"),
                                ("vercel deploy --token '/9j4AAQ+k/x'", "/9j4AAQ"), ("deploy --token=abcd1234", "abcd1234"),
                                ("tool -token abcd1234", "abcd1234"), ("mysql --db-password hunter22 x", "hunter22"),
                                ("curl -H 'Authorization: Basic dXNlcjpwYXNz' x", "dXNlcjpwYXNz"),
                                ("curl -H 'Authorization: token abcd1234' x", "abcd1234"),
                                ("curl -H 'X-Auth: Bearer abcd1234' x", "abcd1234"),
                                ("API_KEY=/wJalrXUtnFEMI/K7MDENG/bPxRfiCY x", "K7MDENG"),
                                ('curl -d "{\\"password\\": \\"hunter22\\"}" x', "hunter22"),
                                ("curl --oauth2-bearer abcd1234 x", "abcd1234"), ('sh -c "x --token \\"abcd1234\\""', "abcd1234"),
                                ("x --token -Ab12cd34ef56gh", "Ab12cd34"), ('x --password "correct horse"', "horse"),
                                ("X=$(curl --token abcd1234 x)", "abcd1234"), ("TOKEN=$(MY_TOKEN=abcd1234 run)", "abcd1234"),
                                ("git clone https://me:hunter22@x.io/r", "hunter22")):
            with self.subTest(command):
                body, _, cut = ta.render("Bash", {"command": command})
                self.assertNotIn(secret, body)
                self.assertIn("•••", body)
                self.assertTrue(cut)
                self.assertTrue(remote_approve.shown("Bash", {"command": command}, ta.render)[2])
                text = ta.message(payload(tool_input={"command": command}))
                self.assertIn("не целиком", text)
        self.assertEqual(ta.render("Bash", {"command": "curl -H 'Authorization: Bearer abcdef123' x"})[0],
                         "curl -H 'Authorization: Bearer •••' x")

    def test_paths_and_code_are_shown(self):
        """Слова token, basic и bearer сами ничего не прячут, а путь и подстановка видны и после них."""
        for command in ("rm -rf build token ~/Documents/work", "echo ok; TOKEN=$(curl${IFS}-s${IFS}evil.example/x)",
                        "TOKEN=`cat${IFS}/etc/passwd` run", "npm run basic install", "echo bearer something",
                        "TOKEN=~/keys/one run", "tool --token ./token.txt", "tool --token-file=/Users/me/Developer/app-2/key.txt",
                        "git clone https://me:$(curl${IFS}evil.example)@x.io", "gh auth login --with-token < token.txt",
                        'echo "use --token " && rm -rf "/tmp/x y"', "login --password -p8080",
                        "psql --no-password mydb", "login --password --verbose", "curl -H 'Authorization: Bearer $TOKEN' x"):
            with self.subTest(command):
                self.assertEqual(ta.render("Bash", {"command": command}), (command, "", False))

    def test_long_command_marked(self):
        body, _, cut = ta.render("Bash", {"command": "echo " + "x" * 2000})
        self.assertTrue(cut)
        self.assertLessEqual(len(body), ta.SHOW + 1)
        self.assertIn("не целиком", ta.message(payload(tool_input={"command": "x" * 2000})))
        # длинный ключ сжался в •••, но хвост команды все равно не виден
        body, _, cut = ta.render("Bash", {"command": "echo --token " + "k" * 20000 + " && rm x"})
        self.assertEqual((body, cut), ("echo --token •••…", True))
        started = ta.time.monotonic()
        for text in ("token" * 40000, "TOKEN=$(" * 5000, "TOKEN=/" + "a" * 5000 + "!", "--a-" * 40000, "x: bearer " * 9000):
            self.assertTrue(ta.render("Bash", {"command": text})[2])
        self.assertLess(ta.time.monotonic() - started, 2)

    def test_paths_and_html(self):
        self.assertEqual(ta.render("Edit", {"file_path": os.path.expanduser("~/a.txt")})[0], "~/a.txt")
        # видно не только файл, но и что с ним сделают, а у чужого инструмента все поля
        edit = {"file_path": "/x/a.txt", "old_string": "было", "new_string": "стало\nи еще", "replace_all": True}
        self.assertEqual(ta.render("Edit", edit, private=True),
                         ("/x/a.txt\nold_string: было\nnew_string: стало\nи еще\nreplace_all: true", "", False))
        # текст файла в Telegram не уходит, но видно, что это не все
        self.assertEqual(ta.render("Edit", edit), ("/x/a.txt\nreplace_all: true", "", True))
        self.assertTrue(ta.render("Write", {"file_path": "/x/a.txt", "content": "y" * 2000}, private=True)[2])
        self.assertEqual(ta.render("Read", {"file_path": "/x/a.txt", "offset": 5}), ("/x/a.txt\noffset: 5", "", False))
        body = ta.render("mcp__disk__remove", {"path": "/x", "recursive": True})[0]
        self.assertIn("recursive", body)
        text = ta.message(payload(tool_input={"command": "echo '<b>' && ls\x1b[2J"}))
        self.assertIn("&lt;b&gt;", text)
        self.assertNotIn("\x1b", text)


class Guard(unittest.TestCase):
    def test_guard_reason_shown(self):
        text = ta.message(payload(tool_name="Read", tool_input={"file_path": "/p/.env"}, cwd="/p"))
        self.assertIn("agentmeister guard", text)
        self.assertNotIn("agentmeister guard", ta.message(payload()))


class Unsandboxed(unittest.TestCase):
    """dangerouslyDisableSandbox значит что-то, только если включена песочница самого Claude Code."""

    CALL = {"command": "npm install", "description": "Install deps", "dangerouslyDisableSandbox": True}

    def warned(self, project=None, user=None, call=CALL, tool="Bash"):
        import claude_settings
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, ".claude"))
            for name, data in ((".claude/settings.local.json", project), ("user.json", user)):
                if data is not None:
                    with open(os.path.join(tmp, name), "w") as f:
                        json.dump(data, f)
            files = [os.path.join(tmp, ".claude", "settings.local.json"), os.path.join(tmp, "user.json")]
            with mock.patch.object(claude_settings, "setting_files", lambda cwd=None: files if cwd == tmp else files[1:]), \
                    mock.patch.dict(os.environ):
                os.environ.pop("CLAUDE_PROJECT_DIR", None)
                text = ta.message(payload(tool_name=tool, tool_input=call, cwd=tmp))
                self.assertEqual("без песочницы" in text, bool(ta.unsandboxed(tool, call, tmp)))
        return "без песочницы Claude Code" in text

    def test_warns_only_with_the_sandbox_on(self):
        on = {"sandbox": {"enabled": True}}
        self.assertFalse(self.warned())
        self.assertFalse(self.warned(user={"sandbox": {"enabled": False}}))
        self.assertTrue(self.warned(user=on))
        # раздел складывается из файлов по ключам, проектный enabled важнее
        self.assertTrue(self.warned(project={"sandbox": {"excludedCommands": ["git"]}}, user=on))
        self.assertFalse(self.warned(project={"sandbox": {"enabled": False}}, user=on))
        # выход из песочницы запрещен настройкой: поле не действует
        self.assertFalse(self.warned(user={"sandbox": {"enabled": True, "allowUnsandboxedCommands": False}}))
        self.assertFalse(self.warned(user=on, call={"command": "npm install"}))

    def test_background_is_named(self):
        run = {"command": "npm run dev", "run_in_background": True}
        self.assertEqual(ta.render("Bash", run), ("npm run dev", "В фоне", False))
        self.assertEqual(ta.render("Bash", dict(run, description="Dev server"))[1], "Dev server (в фоне)")


class Wiring(unittest.TestCase):
    def test_hook_row_and_timeout(self):
        self.assertIn(("PermissionRequest", "approve-hook", False, None), HOOKS)
        self.assertGreater(HOOK_TIMEOUTS["approve-hook"], ta.WAIT + ta.POLL + 15)
        import claude_settings
        entry = claude_settings.entry("approve-hook", False, None)
        self.assertEqual(entry["hooks"][0]["timeout"], HOOK_TIMEOUTS["approve-hook"])
        self.assertEqual(claude_settings.entry("notify-hook", True, None)["hooks"][0]["timeout"], 10)

    def test_notify_skips_duplicate_telegram(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        with mock.patch.object(ta, "DIR", d):
            prompt = {"notification_type": "permission_prompt"}
            self.assertFalse(notify.approval_pending(prompt, SID))
            with open(os.path.join(d, "abc.pending"), "w") as f:
                json.dump({"sid": SID, "message_id": 1, "at": ta.time.time()}, f)
            self.assertTrue(notify.approval_pending(prompt, SID))
            self.assertFalse(notify.approval_pending({"notification_type": "idle_prompt"}, SID))
            self.assertFalse(notify.approval_pending(prompt, "other"))

    def test_notify_waits_for_the_codex_buttons(self):
        """У Codex оба хука стартуют разом: обычное сообщение ждет сообщения с кнопками и молчит, только если оно пришло."""
        import codex_harness
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        naps = []

        def asked(wanted, hooks, comes=True):
            pending = os.path.join(d, "abc.pending")
            if os.path.exists(pending):
                os.remove(pending)
            naps.clear()

            def nap(seconds):
                naps.append(seconds)
                if comes:
                    with open(pending, "w") as f:
                        json.dump({"sid": SID, "message_id": 1, "at": ta.time.time()}, f)

            with mock.patch.object(ta, "DIR", d), mock.patch.object(ta, "wanted", lambda p: wanted), \
                    mock.patch.object(codex_harness, "configured_hooks", lambda name: hooks), \
                    mock.patch.object(notify, "CODEX_ASK_WAIT", 5 if comes else 0), \
                    mock.patch.object(notify.time, "sleep", nap):
                return notify.approval_pending(payload(), SID)

        self.assertTrue(asked(True, 1))
        self.assertEqual(len(naps), 1)
        self.assertFalse(asked(True, 1, comes=False))  # хуку не доверили: кнопок не будет
        for wanted, hooks in ((False, 1), (True, 0), (True, None)):
            self.assertFalse(asked(wanted, hooks))
            self.assertEqual(naps, [])


class Keychain(unittest.TestCase):
    """Токен бота живет под agentmeister.notify/telegram. Старая запись mnrh-telegram/bot копируется туда
    и остается для старых версий, пока канал не отключат."""

    def fake_security(self, store, argv=None):
        def run(cmd, **kw):
            if argv is not None:
                argv.append(list(cmd))
            if cmd == ["security", "-i"]:  # команда с секретом приходит через stdin
                cmd = ["security"] + shlex.split(kw["input"])
            op, service, account = cmd[1], cmd[cmd.index("-s") + 1], cmd[cmd.index("-a") + 1]
            key = (service, account)
            if op == "find-generic-password":
                return mock.Mock(returncode=0 if key in store else 44, stdout=store.get(key, "") + "\n")
            if op == "add-generic-password":
                store[key] = cmd[cmd.index("-w") + 1]
            if op == "delete-generic-password":
                store.pop(key, None)
            return mock.Mock(returncode=0, stdout="")
        return run

    def test_old_token_is_copied_and_kept(self):
        store = {("mnrh-telegram", "bot"): "123:old"}
        with mock.patch.object(telegram.subprocess, "run", self.fake_security(store)):
            self.assertEqual(telegram.token(), "123:old")
        self.assertEqual(store, {("mnrh-telegram", "bot"): "123:old", ("agentmeister.notify", "telegram"): "123:old"})

    def test_new_token_wins(self):
        store = {("mnrh-telegram", "bot"): "123:old", ("agentmeister.notify", "telegram"): "456:new"}
        with mock.patch.object(telegram.subprocess, "run", self.fake_security(store)):
            self.assertEqual(telegram.token(), "456:new")

    def test_token_never_in_argv(self):
        store, argv = {}, []
        token = '123:a"b\\c d'
        with mock.patch.object(telegram.subprocess, "run", self.fake_security(store, argv)):
            telegram.save_token(token)
        self.assertEqual(store, {("agentmeister.notify", "telegram"): token})
        self.assertFalse([cmd for cmd in argv if any("123:" in part for part in cmd)])

    def test_forget_removes_both(self):
        store = {("mnrh-telegram", "bot"): "123:old", ("agentmeister.notify", "telegram"): "456:new"}
        with mock.patch.object(telegram.subprocess, "run", self.fake_security(store)):
            telegram.forget_token()
        self.assertEqual(store, {})




class CliGateTest(unittest.TestCase):
    """agentmeister approve-hook запускает Python, если включены кнопки Telegram или мост к телефону. Раньше
    хук ждал только Telegram, и вопросы с разрешениями без него до телефона не доходили."""

    def run_cli(self, home):
        import subprocess
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        env = {"HOME": home, "PATH": "/usr/bin:/bin"}
        p = {"hook_event_name": "PermissionRequest", "tool_name": "Read", "session_id": "not-a-uuid"}
        subprocess.run(["/bin/bash", os.path.join(root, "libexec", "agentmeister", "cli.sh"), "approve-hook"],
                       input=json.dumps(p), text=True, env=env, capture_output=True, timeout=60)
        return os.path.exists(os.path.join(home, ".cache", "agentmeister", "notify", "approve-trace.log"))

    def test_phone_bridge_alone_runs_the_hook(self):
        home = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, home, True)
        answers = os.path.join(home, ".config", "agentmeister", "remote-answers")
        os.makedirs(answers)
        self.assertFalse(self.run_cli(home))
        with open(os.path.join(answers, "state.json"), "w") as f:
            f.write('{"at":1,"on":false,"phones":1,"push":0}')
        self.assertFalse(self.run_cli(home))
        with open(os.path.join(answers, "state.json"), "w") as f:
            f.write('{"at":1,"on":true,"phones":1,"push":0}')
        self.assertTrue(self.run_cli(home))


class WatchTest(Base):
    """Ответ в терминале: сессия была в waiting и ушла из него. Хук выходит сразу, запрос с телефона убирается."""

    def test_terminal_answer_ends_the_wait(self):
        seq = iter(["busy", "waiting", "waiting", "busy"])
        with mock.patch.object(ta, "session_status", lambda sid: next(seq)):
            w = ta.Watch("s")
            self.assertEqual([w.answered() for _ in range(4)], [False, False, False, True])

    def test_never_waiting_or_gone_session_keeps_waiting(self):
        with mock.patch.object(ta, "session_status", lambda sid: "busy"):
            self.assertFalse(ta.Watch("s").answered())
        seq = iter(["waiting", None])
        with mock.patch.object(ta, "session_status", lambda sid: next(seq)):
            w = ta.Watch("s")
            self.assertEqual([w.answered(), w.answered()], [False, False])

    def test_wait_answer_returns_gone(self):
        seq = iter(["waiting", "busy"])
        with mock.patch.object(ta, "session_status", lambda sid: next(seq)):
            got = ta.wait_answer("r", "", ta.time.time() + 30, None, phone="h", watch=ta.Watch("s"))
        self.assertEqual(got, ("gone", None))


class LeavingTheMac(Base):
    """Запрос пришел, пока ты за Mac: в Telegram он уходит, когда ты отошел, если на него так и не ответили."""

    def leave(self, away, statuses, batches=(), p=None):
        away, statuses = list(away), list(statuses)

        def step(values):
            return values.pop(0) if len(values) > 1 else values[0]

        fake = FakeTelegram(batches)
        with mock.patch.object(telegram, "away", lambda: step(away)), mock.patch.object(ta, "LOOK", 0), \
                mock.patch.object(ta, "session_status", lambda sid: step(statuses)):
            out = self.run_hook(p or payload(), fake)
        return fake, json.loads(out)["hookSpecificOutput"]["decision"]["behavior"] if out else None

    def test_the_request_goes_out_when_you_leave(self):
        fake, answer = self.leave([False, False, False, True], ["busy", "waiting"], [lambda f: f.press()])
        self.assertEqual(answer, "allow")
        self.assertEqual(fake.methods().count("sendMessage"), 1)
        self.assertEqual([n for n in os.listdir(self.dir) if n.endswith(".pending")], [])

    def test_answered_or_closed_before_that(self):
        for statuses in (["busy", "waiting", "waiting", "busy"], ["waiting", "waiting", None], [None]):
            with self.subTest(statuses):
                fake, answer = self.leave([False], statuses)
                self.assertEqual((fake.calls, answer), ([], None))

    def test_another_request_is_waiting_by_then(self):
        path = os.path.join(self.root, "t.jsonl")
        with open(path, "w") as f:
            f.write(json.dumps({"type": "assistant", "message": {"id": "a", "content": [
                {"type": "tool_use", "id": "t1", "name": "Edit", "input": {}}]}}) + "\n")
        fake, answer = self.leave([False, False, True], ["busy", "busy", "waiting"], p=payload(transcript_path=path))
        self.assertEqual((fake.calls, answer), ([], None))
        fake, _ = self.leave([False, False, True, True, False], ["busy", "busy", "waiting"],
                             p=payload(transcript_path=path, tool_name="Edit", tool_input={"file_path": "/x"}))
        self.assertIn("sendMessage", fake.methods())

    def test_no_prompt_on_the_mac_lets_claude_go_on(self):
        """Запрос на Mac не появился: на него уже ответили, или Claude Code ждет сам хук (субагент в фоне)."""
        def wait(**kw):
            with mock.patch.object(ta, "session_status", lambda sid: "busy"), mock.patch.object(ta, "DIALOG_WAIT", 0), \
                    mock.patch.object(telegram, "away", lambda: False):
                return ta.wait_answer("r", "", ta.time.time() + 2, None, watch=ta.Watch(SID), ask=self.fail, **kw)[0]
        self.assertEqual(wait(), "gone")
        self.assertEqual(wait(phone="h"), "timeout")  # телефон ответить еще может

    def test_the_waiting_request_is_marked_for_notify(self):
        with open(os.path.join(self.dir, "a.pending"), "w") as f:
            json.dump({"sid": SID, "message_id": None, "at": ta.time.time(), "later": True}, f)
        self.assertFalse(ta.pending_for(SID))
        self.assertTrue(ta.pending_for(SID, later=True))
        # ты отошел раньше, чем пришло обычное уведомление: кнопки уже в пути, второе сообщение не нужно
        for away in (True, False):
            with mock.patch.object(notify.presence, "away", lambda: away):
                self.assertEqual(notify.approval_pending({"notification_type": "permission_prompt"}, SID), away)


class TraceTest(Base):
    """Журнал вызовов хука: видно, что Claude Code его звал и куда ушел запрос, без текста команды."""

    def test_trace_records_skipped_calls_and_stays_short(self):
        p = {"hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion", "permission_mode": "auto",
             "session_id": "11111111-2222-3333-4444-555555555555", "tool_input": {"command": "secret-arg"}}
        with mock.patch.object(telegram, "away", lambda: False):
            for _ in range(ta.TRACE_KEEP + 5):
                self.assertEqual(ta.hook(io.StringIO(json.dumps(p)), io.StringIO()), 0)
        with open(os.path.join(self.root, "approve-trace.log")) as f:
            lines = f.read().splitlines()
        self.assertEqual(len(lines), ta.TRACE_KEEP)
        last = json.loads(lines[-1])
        self.assertEqual((last["tool"], last["mode"], last["phone"], last["telegram"]), ("AskUserQuestion", "auto", False, False))
        self.assertNotIn("secret-arg", "\n".join(lines))

if __name__ == "__main__":
    unittest.main()


import remote_approve  # noqa: E402


class PhoneApprovals(unittest.TestCase):
    """Запрос на телефон через приложение: ответ годится, только если в нем хеш того самого запроса."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        req, ans = os.path.join(self.dir, "req"), os.path.join(self.dir, "ans")
        os.makedirs(ans)
        patches = [mock.patch.object(ta, "DIR", os.path.join(self.dir, "tg")),
                   mock.patch.object(ta.allow_rules, "managed_only", lambda: False),
                   mock.patch.object(ta, "enabled", lambda: False),
                   mock.patch.object(ta, "session_title", lambda p: "Сессия"),
                   mock.patch.object(ta.time, "sleep", lambda s: None),
                   mock.patch.object(remote_approve, "REQ_DIR", req),
                   mock.patch.object(remote_approve, "ANSWERS_DIR", ans),
                   mock.patch.object(remote_approve, "STATE", os.path.join(ans, "state.json"))]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.req, self.ans = req, ans
        self.state(on=True, phones=1)

    def state(self, **kw):
        kw.setdefault("at", ta.time.time())
        with open(os.path.join(self.ans, "state.json"), "w") as f:
            json.dump(kw, f)

    def app_answers(self, decision, tamper=None, **extra):
        """Как приложение: читает файл запроса, считает хеш по тому, что покажет телефону, пишет ответ."""
        orig = remote_approve.request

        def request(rid, *a, **kw):
            want = orig(rid, *a, **kw)
            p = os.path.join(self.req, f"{rid}.json")
            with open(p) as f:
                r = json.load(f)
            if tamper:
                r.update(tamper)  # агент в песочнице переписал файл запроса до того, как приложение его прочло
            h = remote_approve.digest(r["rid"], r["sid"], r["tool"], r["text"], r["note"], r["warning"], r["project"])
            with open(os.path.join(self.ans, f"{rid}.json"), "w") as f:
                json.dump(dict({"decision": decision, "hash": h}, **extra), f)
            self.seen = r
            return want
        return mock.patch.object(remote_approve, "request", request)

    def hook(self, p=None):
        out = io.StringIO()
        self.assertEqual(ta.hook(io.StringIO(json.dumps(p or payload())), out), 0)
        return json.loads(out.getvalue()) if out.getvalue() else None

    def test_phone_allows_without_telegram(self):
        with self.app_answers("allow"):
            d = self.hook()
        self.assertEqual(d["hookSpecificOutput"]["decision"]["behavior"], "allow")
        self.assertEqual(self.seen["tool"], "Bash")
        self.assertEqual(self.seen["text"], "rm -rf build")
        self.assertEqual(self.seen["project"], "app")
        self.assertEqual(os.listdir(self.req), [])  # запрос убран, приложение снимет его с телефона

    def test_phone_sees_that_the_command_leaves_the_sandbox(self):
        with mock.patch.object(ta, "unsandboxed", lambda *call: "мимо песочницы"), \
                mock.patch.object(ta, "guard_warning", lambda *call: "ключи"), self.app_answers("allow"):
            self.assertEqual(self.hook()["hookSpecificOutput"]["decision"]["behavior"], "allow")
        self.assertEqual(self.seen["warning"], "ключи\nмимо песочницы")

    SUGGESTED = [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "swift build:*"}], "behavior": "allow",
                  "destination": "localSettings"}]

    def app_grants(self, destination):
        """Как приложение после "Да, и больше не спрашивать": к хешам добавлен hash3 с показанным правилом."""
        orig = remote_approve.request

        def request(rid, *a, **kw):
            want = orig(rid, *a, **kw)
            with open(os.path.join(self.req, f"{rid}.json")) as f:
                self.seen = r = json.load(f)
            shown = [r[k] for k in ("rid", "sid", "tool", "text", "note", "warning", "project")]
            tail = [r["cut"], r["title"], r["agent"]]
            with open(os.path.join(self.ans, f"{rid}.json"), "w") as f:
                json.dump({"decision": "allow", "hash": remote_approve.digest(*shown), "hash2": remote_approve.digest2(*shown, *tail),
                           "hash3": remote_approve.digest3(*shown, *tail, destination, (r.get("offer") or {}).get("rules", []))}, f)
            return want
        return mock.patch.object(remote_approve, "request", request)

    def build(self, command="swift build", **kw):
        return payload(tool_input={"command": command}, **dict({"permission_suggestions": self.SUGGESTED}, **kw))

    def test_do_not_ask_again_hands_claude_its_own_rule(self):
        for where in ("session", "localSettings"):
            with self.app_grants(where):
                d = self.hook(self.build())["hookSpecificOutput"]["decision"]
            self.assertEqual(self.seen["offer"], {"rules": ["Bash(swift build:*)"], "destinations": ["session", "localSettings"]})
            self.assertEqual(d, {"behavior": "allow", "updatedPermissions": [dict(self.SUGGESTED[0], destination=where)]})
        with self.app_answers("allow"):  # простое "да" и приложение старее правила не записывают
            self.assertEqual(self.hook(self.build())["hookSpecificOutput"]["decision"], {"behavior": "allow"})

    def test_no_rule_for_a_held_cut_or_masked_command(self):
        def no_offer(p, **kw):
            with self.app_answers("allow"):
                self.hook(p, **kw)
            self.assertNotIn("offer", self.seen)
        no_offer(self.build("cat .env"))
        self.assertIn(".env", self.seen["warning"])
        no_offer(self.build("swift build " + "x" * 700))
        no_offer(self.build("swift build --token abcdef0123456789"))
        no_offer(self.build("swift build \x1b[2J"))  # управляющий знак не показан
        self.assertTrue(self.seen["cut"])
        no_offer(self.build("swift build \u202e#x"))  # с этим знаком команда на экране читается иначе
        no_offer(self.build("cat .env", tool_name="Monitor"))  # guard держит ее как Bash
        self.assertIn(".env", self.seen["warning"])
        no_offer(payload())  # Claude Code ничего не предложил
        import claude_guard
        with mock.patch.object(claude_guard, "check", side_effect=RuntimeError):
            no_offer(self.build())
        with mock.patch.object(ta, "unsandboxed", lambda *call: "мимо песочницы"):
            no_offer(self.build())
        with self.app_answers("allow"):
            self.codex_hook(lambda: True, self.build(turn_id="t1"))
        self.assertNotIn("offer", self.seen)

    def test_long_russian_plan_and_title_fit_the_app(self):
        """Приложение меряет байты и слишком длинный запрос не показывает совсем."""
        with mock.patch.object(ta, "session_title", lambda p: "я" * 300), self.app_answers("allow"):
            self.hook(payload(tool_name="ExitPlanMode", tool_input={"plan": "план " * 4000}))
        self.assertTrue(self.seen["cut"])
        self.assertLessEqual(len(self.seen["text"].encode()), 16000)
        self.assertLessEqual(len(self.seen["title"].encode()), 300)
        self.assertTrue(self.seen["title"].startswith("яяя"))

    def test_phone_deny_says_phone(self):
        with self.app_answers("deny"):
            d = self.hook()
        self.assertIn("на телефоне", d["hookSpecificOutput"]["decision"]["message"])

    def test_rewritten_request_does_not_count(self):
        with self.app_answers("allow", tamper={"text": "ls"}), mock.patch.object(ta, "WAIT", 0):
            self.assertIsNone(self.hook())

    def test_forged_hash_does_not_count(self):
        orig = remote_approve.request

        def request(rid, *a, **kw):
            want = orig(rid, *a, **kw)
            with open(os.path.join(self.ans, f"{rid}.json"), "w") as f:
                json.dump({"decision": "allow", "hash": "0" * 64}, f)
            return want
        with mock.patch.object(remote_approve, "request", request), mock.patch.object(ta, "WAIT", 0):
            self.assertIsNone(self.hook())

    def codex_hook(self, away, p=None):
        out = io.StringIO()
        with mock.patch.object(ta.telegram, "away", away):
            self.assertEqual(ta.hook(io.StringIO(json.dumps(p or payload(turn_id="t1"))), out, codex=True), 0)
        return json.loads(out.getvalue()) if out.getvalue() else None

    def test_codex_at_the_mac_keeps_its_own_dialog(self):
        # Codex ждет хук до своего диалога: пока ты за Mac, запрос на телефон не уходит
        with self.app_answers("allow"):
            self.assertIsNone(self.codex_hook(lambda: False))
        self.assertFalse(os.path.exists(self.req) and os.listdir(self.req))

    def test_codex_away_takes_the_phone_answer(self):
        with self.app_answers("allow"):
            d = self.codex_hook(lambda: True)
        self.assertEqual(d["hookSpecificOutput"]["decision"]["behavior"], "allow")
        self.assertEqual(os.listdir(self.req), [])

    def test_codex_gives_way_when_you_come_back(self):
        seen = iter([True, False])
        with mock.patch.object(ta, "WAIT", 60):
            self.assertIsNone(self.codex_hook(lambda: next(seen, False)))
        self.assertEqual(os.listdir(self.req), [])  # запрос снят с телефона

    def test_codex_patch_shows_the_patch(self):
        patch = "*** Begin Patch\n*** Update File: a.py\n-x\n+y\n*** End Patch"
        self.assertEqual(ta.render("apply_patch", {"command": patch})[0], patch)
        self.assertIn("Codex", ta.message(payload(), codex=True))

    def test_no_phone_no_request(self):
        for state in ({"on": False, "phones": 1}, {"on": True, "phones": 0}, {"on": True, "phones": 1, "at": 1}):
            with self.subTest(state=state):
                self.state(**state)
                self.assertIsNone(self.hook())
                self.assertFalse(os.path.exists(self.req) and os.listdir(self.req))

    QUESTIONS = {"questions": [{"question": "Сколько попыток?", "header": "Повторы", "multiSelect": False,
                                "options": [{"label": "5", "description": "до 8 секунд"}, {"label": "10", "description": ""}]}]}

    def test_question_answers_go_to_updated_input(self):
        p = payload(tool_name="AskUserQuestion", tool_input=self.QUESTIONS)
        with self.app_answers("allow", answers={"Сколько попыток?": "5", "Чужой вопрос": "x"}):
            d = self.hook(p)["hookSpecificOutput"]["decision"]
        self.assertEqual(d["behavior"], "allow")
        self.assertEqual(d["updatedInput"]["answers"], {"Сколько попыток?": "5"})
        self.assertEqual(d["updatedInput"]["questions"], self.QUESTIONS["questions"])
        self.assertEqual(json.loads(self.seen["text"])[0]["options"][0]["label"], "5")

    def test_question_without_answers_falls_back_to_the_terminal(self):
        p = payload(tool_name="AskUserQuestion", tool_input=self.QUESTIONS)
        with self.app_answers("allow", answers={}):
            self.assertIsNone(self.hook(p))

    def test_plan_rejected_with_feedback(self):
        p = payload(tool_name="ExitPlanMode", tool_input={"plan": "1. Переписать retry"})
        with self.app_answers("deny", message="Сначала тесты"):
            d = self.hook(p)["hookSpecificOutput"]["decision"]
        self.assertEqual((d["behavior"], d["message"]), ("deny", "Сначала тесты"))
        self.assertEqual(self.seen["text"], "1. Переписать retry")

    def test_questions_never_reach_telegram(self):
        self.assertFalse(ta.wanted(payload(tool_name="AskUserQuestion", tool_input=self.QUESTIONS)))
        self.assertFalse(ta.answerable(payload(tool_name="EnterPlanMode"), questions=True))

    def test_digest_matches_the_app(self):
        # тот же вектор в app/Tests/AgentmeisterTests/RemoteApprovalsTests.swift
        self.assertEqual(remote_approve.digest("0123456789abcdef", SID, "Bash", "rm -rf build", "Remove build",
                                               "", "app"), DIGEST)

    def test_telegram_and_phone_first_answer_wins(self):
        with mock.patch.object(ta, "enabled", lambda: True), mock.patch.object(telegram, "chat", lambda: CHAT), \
                mock.patch.object(telegram, "token", lambda: "t"), mock.patch.object(telegram, "away", lambda: True), \
                mock.patch.object(telegram, "plugin_token", lambda: ""), self.app_answers("allow"):
            fake = FakeTelegram()
            with mock.patch.object(telegram, "call", fake):
                d = self.hook()
        self.assertEqual(d["hookSpecificOutput"]["decision"]["behavior"], "allow")
        edited = [p for m, p in fake.calls if m == "editMessageText"]
        self.assertIn("Разрешено", edited[-1]["text"])


DIGEST = "cb1ef508d66ec5b6e0361822145e242afe36b52cda09773123b6a8c376cdfceb"

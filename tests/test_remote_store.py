"""Настройки удаленного доступа на Mac (libexec/agentmeister/lib/remote.py)."""
import io
import json
import os
import stat
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib"))
import mnrhlib  # noqa: E402
import remote  # noqa: E402


class Store(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        d = os.path.join(self.tmp.name, "remote")
        patches = [mock.patch.object(remote, "REMOTE_DIR", d), mock.patch.object(remote, "RELAY", os.path.join(d, "relay.json")),
                   mock.patch.object(remote, "TOKEN", os.path.join(d, "admin-token")),
                   mock.patch.object(remote, "PHONES", os.path.join(d, "phones.json")),
                   mock.patch.object(remote, "MAC_KEY", os.path.join(d, "mac-key")),
                   mock.patch.object(remote, "FCM", os.path.join(d, "fcm.json")),
                   mock.patch.object(remote, "ACCESS", os.path.join(d, "access-key")),
                   mock.patch.object(remote, "SEALED", os.path.join(d, "admin-sealed.json")),
                   mock.patch.object(remote, "CLAIM", os.path.join(d, "mailbox-secret")),
                   mock.patch.object(remote, "BOXES", os.path.join(d, "mailboxes.json")),
                   mock.patch.object(mnrhlib, "lang", lambda: "en")]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.dir = d

    def run_cli(self, *argv, stdin=""):
        out, err = io.StringIO(), io.StringIO()
        fake = io.StringIO(stdin)
        fake.isatty = lambda: False
        with redirect_stdout(out), redirect_stderr(err), mock.patch.object(sys, "stdin", fake), \
                mock.patch.object(remote, "ensure_approve_hook", lambda: None):
            code = remote.main(list(argv))
        return code, out.getvalue(), err.getvalue()

    def boxes(self):
        with open(remote.BOXES) as f:
            return json.load(f)

    def test_push_key_is_copied_without_extras_and_closed(self):
        src = os.path.join(self.tmp.name, "sa.json")
        key = {"type": "service_account", "project_id": "agentmeister", "private_key_id": "abc",
               "private_key": "-----BEGIN PRIVATE KEY-----\nMII\n-----END PRIVATE KEY-----\n",
               "client_email": "push@agentmeister.iam.gserviceaccount.com", "token_uri": "https://oauth2.googleapis.com/token"}
        with open(src, "w") as f:
            json.dump(key, f)
        code, out, _ = self.run_cli("push", src)
        self.assertEqual(code, 0)
        self.assertIn("agentmeister", out)
        saved = os.path.join(self.dir, "fcm.json")
        self.assertEqual(os.stat(saved).st_mode & 0o777, 0o600)
        with open(saved) as f:
            self.assertEqual(set(json.load(f)), {"project_id", "client_email", "private_key", "token_uri"})
        self.assertEqual(remote.state()["push"], "agentmeister")
        self.assertNotIn("PRIVATE", json.dumps(remote.state()))
        self.assertEqual(self.run_cli("push", "off")[0], 0)
        self.assertIsNone(remote.state()["push"])

    def test_push_rejects_other_files(self):
        src = os.path.join(self.tmp.name, "google-services.json")
        with open(src, "w") as f:
            json.dump({"project_info": {"project_id": "agentmeister"}}, f)
        code, _, err = self.run_cli("push", src)
        self.assertEqual(code, 1)
        self.assertIn("service account", err)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "fcm.json")))

    def test_shared_relay_needs_no_admin_token(self):
        code, out, _ = self.run_cli("relay", "default")
        self.assertEqual(code, 0)
        st = remote.state()
        self.assertEqual((st["relay"], st["page"], st["shared"]), (remote.DEFAULT_RELAY, remote.DEFAULT_PAGE, True))
        self.assertEqual(os.stat(remote.BOXES).st_mode & 0o777, 0o600)
        first = self.boxes()
        self.assertEqual(len(first[remote.DEFAULT_RELAY]["secret"]), 43)
        self.assertEqual(self.run_cli("on")[0], 0)  # без токена: Mac войдет секретом ящика
        self.run_cli("relay", "default")
        self.assertEqual(self.boxes(), first)  # секрет не меняется: иначе ящик станет чужим

    def test_relay_and_page_and_mailbox(self):
        r = remote.set_relay("https://Relay.Example/", "https://phone.example")
        self.assertEqual((r["url"], r["page"]), ("https://relay.example", "https://phone.example"))
        self.assertRegex(r["mailbox"], r"^[A-Za-z0-9_-]{32}$")
        mine = self.boxes()["https://relay.example"]
        self.assertEqual(r["mailbox"], remote.mailbox_id(mine["secret"]))
        self.assertEqual(mine["mailbox"], r["mailbox"])
        # у другого ретранслятора свой ящик и свой секрет, а на прежнем телефоны находят прежний
        other = remote.set_relay("https://other.example")["mailbox"]
        self.assertNotEqual(other, r["mailbox"])
        self.assertNotEqual(self.boxes()["https://other.example"]["secret"], mine["secret"])
        self.assertEqual(remote.set_relay("https://relay.example")["mailbox"], r["mailbox"])
        self.assertEqual(self.boxes()["https://relay.example"], mine)
        self.assertEqual(stat.S_IMODE(os.stat(self.dir).st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(os.stat(remote.RELAY).st_mode), 0o600)

    def test_old_secret_stays_with_its_relay(self):
        """Настройки до mailboxes.json: телефоны знают ящик этого адреса, а новому адресу старый секрет не уходит."""
        os.makedirs(self.dir)
        old = "s" * 43
        with open(remote.CLAIM, "w") as f:
            f.write(old + "\n")
        with open(remote.RELAY, "w") as f:
            json.dump({"url": "https://relay.example", "page": "https://phone.example", "mailbox": "m" * 32, "enabled": True}, f)
        # тот же адрес: ящик и секрет прежние
        self.assertEqual(self.run_cli("off")[0], 0)
        self.assertEqual(self.run_cli("on")[0], 0)
        self.assertEqual(remote.relay()["mailbox"], "m" * 32)
        self.assertEqual(self.boxes(), {"https://relay.example": {"mailbox": "m" * 32, "secret": old}})
        self.assertFalse(os.path.exists(remote.CLAIM))
        r = remote.set_relay("https://other.example")
        self.assertNotEqual(r["mailbox"], "m" * 32)
        self.assertNotEqual(self.boxes()["https://other.example"]["secret"], old)
        self.assertEqual(remote.set_relay("https://relay.example")["mailbox"], "m" * 32)

    def test_mailbox_older_than_secrets_keeps_its_id(self):
        os.makedirs(self.dir)
        with open(remote.RELAY, "w") as f:
            json.dump({"url": "https://relay.example", "page": "https://phone.example", "mailbox": "m" * 32}, f)
        remote.set_enabled(True)
        self.assertEqual(self.boxes()["https://relay.example"]["mailbox"], "m" * 32)
        self.assertEqual(remote.relay()["mailbox"], "m" * 32)

    def test_bad_addresses(self):
        for url in ("http://relay.example", "https://relay.example/path", "relay.example", "https://a b", ""):
            with self.subTest(url=url), self.assertRaises(remote.RemoteError):
                remote.set_relay(url)
        with self.assertRaises(remote.RemoteError):  # страница не может жить на ретрансляторе
            remote.set_relay("https://relay.example", "https://relay.example")

    def test_token_from_stdin_only(self):
        code, _, err = self.run_cli("token", stdin="short")
        self.assertEqual(code, 1)
        self.assertFalse(remote.has_token())
        code, out, _ = self.run_cli("token", stdin="t" * 43 + "\n")
        self.assertEqual(code, 0)
        self.assertTrue(remote.has_token())
        self.assertEqual(stat.S_IMODE(os.stat(remote.TOKEN).st_mode), 0o600)
        self.assertNotIn("t" * 43, out)
        tty = io.StringIO("x" * 40)
        tty.isatty = lambda: True
        with mock.patch.object(sys, "stdin", tty), redirect_stderr(io.StringIO()):
            self.assertEqual(remote.main(["token"]), 1)

    def test_access_key_and_admin_token_replace_each_other(self):
        key = "amr_" + "k" * 43
        self.run_cli("token", stdin="t" * 43)
        code, out, _ = self.run_cli("token", stdin=key + "\n")
        self.assertEqual(code, 0)
        self.assertNotIn(key, out)
        self.assertEqual(stat.S_IMODE(os.stat(remote.ACCESS).st_mode), 0o600)
        st = remote.state()
        self.assertEqual((st["token"], st["accessKey"]), (False, True))
        self.assertNotIn(key, json.dumps(st))
        self.assertEqual(self.run_cli("token", stdin=key[:-3])[0], 1)  # обрезанный ключ не становится токеном
        self.assertEqual(remote.state()["token"], False)
        self.run_cli("token", stdin="t" * 43)
        self.assertEqual((remote.has_token(), remote.has_access_key()), (True, False))
        # ключ администратора хранится на месте токена: им же выдаются ключи
        self.run_cli("token", stdin=key)
        self.run_cli("token", stdin="ama_" + "k" * 43)
        self.assertEqual((remote.has_token(), remote.has_access_key()), (True, False))
        self.assertEqual(self.run_cli("token", stdin="ama_" + "k" * 40)[0], 1)

    def test_token_stays_with_its_relay(self):
        remote.set_relay("https://a.example", "https://phone.example")
        remote.set_token("t" * 43)
        self.assertEqual(remote.relay()["key_for"], "https://a.example")
        remote.set_relay("https://b.example")
        st = remote.state()
        self.assertEqual((st["relay"], st["token"]), ("https://b.example", False))
        self.assertIn("admin token", self.run_cli("keys")[2])  # токен не уходит на новый адрес
        remote.set_relay("https://a.example")
        self.assertTrue(remote.state()["token"])
        remote.set_relay("https://b.example")
        remote.set_token("amr_" + "k" * 43)
        self.assertEqual((remote.relay()["key_for"], remote.state()["accessKey"]), ("https://b.example", True))

    def test_token_without_binding_belongs_to_the_old_relay(self):
        remote.set_relay("https://a.example", "https://phone.example")
        remote.set_token("t" * 43)
        r = remote.relay()
        r["key_for"] = None
        remote.save_relay(r)  # настройки до привязки ключа к адресу
        remote.set_relay("https://b.example")
        self.assertEqual(remote.relay()["key_for"], "https://a.example")
        self.assertFalse(remote.state()["token"])

    def test_token_before_any_relay_belongs_to_the_first_one(self):
        remote.set_token("t" * 43)
        remote.set_relay("https://a.example", "https://phone.example")
        self.assertEqual(remote.relay()["key_for"], "https://a.example")
        self.assertTrue(remote.state()["token"])

    def test_keys_are_managed_with_the_admin_token(self):
        self.assertIn("admin token", self.run_cli("keys")[2])
        remote.set_relay("https://relay.example", "https://phone.example")
        remote.set_token("t" * 43)
        asked = []

        def admin(**msg):
            asked.append(msg)
            return {"keys": {"required": False, "keys": [{"id": "aa", "name": "Anna", "role": "user", "macs": 3, "phones": 0, "rate": 2500000,
                                                           "added": 1, "seen": 0, "online": 0},
                                                          {"id": "dd", "name": "Me", "role": "admin", "added": 1, "seen": 0, "online": 1}],
                             "requests": [{"id": "cc", "email": "max@example.com", "about": "Kotlin", "at": 1}]},
                    "add": {"id": "bb", "name": "Max", "key": "amr_x"}, "revoke": {"ok": True}, "set": {"ok": True}}[msg["op"]]
        with mock.patch.object(remote, "admin", admin):
            out = self.run_cli("keys")[1]
            self.assertIn("aa  Anna  Mac: 3, any number of phones, 2.5 MB/s  never connected", out)
            self.assertIn("dd  Me  admin, no limits", out)
            self.run_cli("keys", "add", "Second", "Mac", "--admin")
            self.assertEqual(asked[-1], {"op": "add", "name": "Second Mac", "role": "admin"})
            self.run_cli("keys", "add", "Max", "--macs", "1", "--speed", "0.5")
            self.assertEqual(asked[-1], {"op": "add", "name": "Max", "macs": 1, "rate": 500000})
            self.run_cli("keys", "set", "aa", "--phones", "2", "--name", "Anna K")
            self.assertEqual(asked[-1], {"op": "set", "id": "aa", "phones": 2, "name": "Anna K"})
            self.run_cli("keys", "add", "--macs", "1", "--", "--odd")
            self.assertEqual(asked[-1], {"op": "add", "name": "--odd", "macs": 1})
            n = len(asked)
            for bad in (["add", "X", "--admin", "--macs", "1"], ["add", "X", "--macs", "-1"], ["set", "aa"], ["set", "aa", "--admin"], ["add", "X", "--nope"]):
                self.assertEqual(self.run_cli("keys", *bad)[0], 1, bad)
            self.assertEqual(len(asked), n)
            self.run_cli("keys", "approve", "cc", "--macs", "1")
            self.assertEqual(asked[-1], {"op": "add", "name": "max@example.com", "request": "cc", "macs": 1})
            self.assertIn("without a key", out)
            self.assertEqual(json.loads(self.run_cli("keys", "--json")[1])["keys"][0]["id"], "aa")
            self.assertEqual(self.run_cli("keys", "add", "Max", "B")[1], "amr_x\n")
            self.assertIn("request cc  max@example.com", out)
            self.assertEqual(self.run_cli("keys", "approve", "cc")[1], "amr_x\n")
            self.assertEqual(asked[-1], {"op": "add", "name": "max@example.com", "request": "cc"})
            self.assertEqual(self.run_cli("keys", "approve", "zz")[0], 1)
            self.run_cli("keys", "add", "Max", "B")
            self.assertEqual(self.run_cli("keys", "revoke", "aa")[0], 0)
            self.assertEqual(self.run_cli("keys", "nonsense")[0], 1)
        self.assertEqual(asked[-2:], [{"op": "add", "name": "Max B"}, {"op": "revoke", "id": "aa"}])

    def test_mac_logs_in_with_its_own_key_once_the_admin_key_is_sealed(self):
        remote.set_relay("https://relay.example", "https://phone.example")
        remote.set_token("ama_" + "x" * 43)
        asked, opened = [], {}

        def admin(**msg):
            asked.append(msg)
            return {"keys": {"keys": [], "required": True, **opened}, "add": {"id": "bb", "key": "amr_" + "y" * 43}}[msg["op"]]
        with mock.patch.object(remote, "admin", admin):
            # без копии под Touch ID ключ администратора не стирается
            code, _, err = self.run_cli("login-key")
            self.assertEqual((code, asked), (1, []))
            self.assertIn("Touch ID", err)
            with open(remote.SEALED, "w") as f:
                json.dump({"relay": "https://relay.example"}, f)
            opened["open"] = False      # такой ретранслятор ключ пользователя не пустит
            self.assertEqual(self.run_cli("login-key")[0], 1)
            self.assertTrue(remote.state()["token"])
            opened["open"] = True
            self.assertEqual(self.run_cli("login-key")[:2], (0, "bb\n"))
        self.assertEqual({f: v for f, v in asked[-1].items() if f != "name"},
                         {"op": "add", "role": "user", "own": True, "macs": 0, "phones": 0, "rate": 0})
        self.assertRegex(asked[-1]["name"], "^Mac .")
        s = remote.state()
        self.assertEqual((s["token"], s["accessKey"], s["adminSealed"]), (False, True, True))
        # дальше ключами управляют только с ключом, который открыл Touch ID
        self.assertIn("Touch ID", self.run_cli("keys")[2])
        with mock.patch.object(remote, "_no_redirects", lambda: self.Answer()):
            self.assertEqual(self.run_cli("keys", "--admin-stdin", "--json", stdin="ama_opened\n")[0], 0)
        self.assertEqual(self.Answer.auth, "Bearer ama_opened")
        remote.given = None
        # у другого ретранслятора этот ключ ни при чем
        remote.set_relay("https://other.example")
        self.assertFalse(remote.state()["adminSealed"])
        # там тоже убрали ключ, и первый ушел в свой файл (RelayAdminKey.store): вернулись, и он на месте
        os.rename(remote.SEALED, remote.SEALED.replace(".json", "-5b1ee9f74124d862.json"))
        with open(remote.SEALED, "w") as f:
            json.dump({"relay": "https://other.example"}, f)
        self.assertTrue(remote.state()["adminSealed"])
        # ключ открыли для первого, а Mac уже перевели: второму он не уходит
        self.Answer.auth = None
        with mock.patch.object(remote, "_no_redirects", lambda: self.Answer()):
            code, _, err = self.run_cli("keys", "--admin-stdin", "--json", stdin="ama_first\nhttps://relay.example\n")
            self.assertEqual((code, self.Answer.auth), (1, None))
            self.assertIn("Touch ID", err)
            self.assertEqual(self.run_cli("keys", "--admin-stdin", "--json", stdin="ama_second\nhttps://other.example\n")[0], 0)
        self.assertEqual(self.Answer.auth, "Bearer ama_second")
        remote.given = None
        remote.set_relay("https://relay.example")
        self.assertTrue(remote.state()["adminSealed"])
        remote.set_relay("https://third.example")
        self.assertFalse(remote.state()["adminSealed"])

    class Answer:
        """Вместо ретранслятора: запоминает заголовок и отвечает пустым списком."""
        auth = None

        def open(self, req, timeout):
            type(self).auth = req.get_header("Authorization")
            return io.BytesIO(b'{"keys": [], "required": true}')

    def test_keys_show_how_the_relay_is_doing(self):
        status = {"version": "1.84.1", "build": "0123456789ab", "uptime": 6 * 86400 + 5, "macs": 3, "phones": 5, "waiting": 0,
                  "push": {"sent": 214, "failed": 2, "error": "HTTPError 404", "at": 1_765_500_000}, "mail": {"sent": 1, "failed": 0}}
        with mock.patch.object(remote, "admin", lambda **msg: {"required": True, "keys": [], "status": status}):
            out = self.run_cli("keys")[1].split("\n")
        self.assertEqual(out[0], "Relay 1.84.1 (0123456789ab), up 6 d. Macs connected: 3, phones: 5")
        self.assertRegex(out[1], r"^Push in 24 hours: 214, failed: 2, last error HTTPError 404 at \d\d:\d\d$")
        self.assertEqual(out[2:4], ["Emails in 24 hours: 1, failed: 0", "no keys"])
        self.assertEqual(remote.relay_status(None), [])     # старый ретранслятор

    def test_approve_asks_the_relay_to_email_the_key(self):
        asked, mailed = [], True

        def admin(**msg):
            asked.append(msg)
            return {"keys": {"keys": [], "mail": True, "requests": [{"id": "cc", "email": "max@example.com", "about": "", "at": 1}]},
                    "add": {"id": "bb", "key": "amr_x", "mailed": mailed}}[msg["op"]]
        with mock.patch.object(remote, "admin", admin):
            self.assertEqual(self.run_cli("keys", "approve", "cc")[1],
                             "✓ the email to max@example.com was handed to the mail server. Keep the key until they confirm it arrived\namr_x\n")
            self.assertEqual(asked[-1], {"op": "add", "name": "max@example.com", "request": "cc", "mail": True})
            mailed = False
            self.assertEqual(self.run_cli("keys", "approve", "cc")[1],
                             "✗ the email to max@example.com didn't go out, send the key yourself\namr_x\n")
            self.assertEqual(self.run_cli("keys", "approve", "cc", "--no-mail")[1], "amr_x\n")
            self.assertNotIn("mail", asked[-1])
            self.assertEqual(self.run_cli("keys", "approve", "cc", "--admin")[1], "amr_x\n")
            self.assertNotIn("mail", asked[-1])

    def test_on_needs_addresses(self):
        with self.assertRaises(remote.RemoteError):
            remote.set_enabled(True)
        remote.set_relay("https://relay.example", "https://phone.example")
        # токен администратора не обязателен: на открытом ретрансляторе Mac входит секретом ящика
        remote.set_enabled(True)
        self.assertTrue(remote.relay()["enabled"])
        self.assertEqual(self.run_cli("off")[0], 0)
        self.assertFalse(remote.relay()["enabled"])

    def test_state_has_no_secrets_and_forget(self):
        remote.set_relay("https://relay.example", "https://phone.example")
        remote.set_token("secret-token-" + "x" * 30)
        os.makedirs(self.dir, exist_ok=True)
        with open(remote.PHONES, "w") as f:
            json.dump({"phones": [{"id": "p1", "name": "", "device": "iPhone", "pub": "AAAA", "token_sha256": "ab",
                                   "added": 1765500000}, {"id": "p2", "name": "iPad", "pub": "BBBB",
                                                         "app": {"platform": "ios", "version": "0.1.1", "build": 33}}]}, f)
        with open(remote.MAC_KEY, "w") as f:
            json.dump({"kind": "enclave", "data": "blob"}, f)
        s = remote.state()
        text = json.dumps(s)
        for secret in ("secret-token", "AAAA", "token_sha256", "blob", "mailbox\": \""):
            self.assertNotIn(secret, text)
        self.assertEqual(s["key"], "enclave")
        self.assertEqual([p["id"] for p in s["phones"]], ["p1", "p2"])
        self.assertEqual([p["mac"] for p in s["phones"]], [False, False])
        self.assertEqual([p["app"] for p in s["phones"]], [None, {"platform": "ios", "version": "0.1.1", "build": 33}])
        self.assertIn("p2  iPad      0.1.1", self.run_cli()[1])
        self.assertEqual(self.run_cli("rename", "p1", "Рабочий", "телефон\n")[0], 0)
        self.assertEqual(remote.phones()[0], {"id": "p1", "name": "Рабочий телефон", "device": "iPhone", "pub": "AAAA",
                                              "token_sha256": "ab", "added": 1765500000})
        self.assertEqual(self.run_cli("rename", "p1", "я" * 60)[0], 0)
        self.assertEqual(remote.phones()[0]["name"], "я" * 40)
        self.assertEqual(self.run_cli("rename", "p1", "")[0], 0)
        self.assertNotIn("name", remote.phones()[0])
        self.assertEqual(self.run_cli("rename", "nope", "x")[0], 1)
        self.assertEqual(self.run_cli("rename", "p1")[0], 2)
        self.assertEqual(self.run_cli("forget", "p1")[0], 0)
        self.assertEqual([p["id"] for p in remote.phones()], ["p2"])
        self.assertEqual(self.run_cli("forget", "nope")[0], 1)
        code, out, _ = self.run_cli("state")
        self.assertEqual(json.loads(out)["phones"][0]["name"], "iPad")

    def test_device_access(self):
        os.makedirs(self.dir, exist_ok=True)
        with open(remote.PHONES, "w") as f:
            json.dump({"phones": [{"id": "p1", "name": "iPad", "pub": "AAAA", "seen": 1765500000}, {"id": "p2", "pub": "BBBB", "access": "future"}]}, f)
        # уровень из новой версии: эта дает только уведомления, а не все
        self.assertEqual([p["access"] for p in remote.state()["phones"]], ["all", "alerts"])
        self.assertEqual(self.run_cli("access", "p1", "answer")[0], 0)
        self.assertEqual(remote.phones()[0], {"id": "p1", "name": "iPad", "pub": "AAAA", "seen": 1765500000, "access": "answer"})
        self.assertEqual(remote.state()["phones"][0]["seen"], 1765500000)
        self.assertIn("view and answer", self.run_cli()[1])
        self.assertEqual(self.run_cli("access", "p1", "all")[0], 0)
        self.assertNotIn("access", remote.phones()[0])
        self.assertEqual(self.run_cli("access", "p1", "everything")[0], 1)
        self.assertEqual(self.run_cli("access", "nope", "all")[0], 1)

    def test_another_mac_is_not_a_phone(self):
        os.makedirs(self.dir, exist_ok=True)
        with open(remote.PHONES, "w") as f:
            json.dump({"phones": [{"id": "p1", "device": "mbp-1", "kind": "mac"}, {"id": "p2", "device": "mbp-2", "alertPub": "CCCC"},
                                  {"id": "p3", "device": "Pixel"}]}, f)
        s = remote.state()
        self.assertEqual([p["mac"] for p in s["phones"]], [True, True, False])
        self.assertNotIn("CCCC", json.dumps(s))

    def test_status_and_sandbox_message(self):
        code, out, _ = self.run_cli()
        self.assertEqual(code, 0)
        self.assertIn("Remote access: off", out)
        with mock.patch.object(remote, "set_enabled", side_effect=PermissionError):
            code, _, err = self.run_cli("on")
        self.assertEqual(code, 1)
        self.assertIn("closed to proxied sessions", err)

    def test_cli_dispatch(self):
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        with open(os.path.join(root, "libexec", "agentmeister", "cli.sh")) as f:
            self.assertIn('remote) shift; exec /usr/bin/python3 "$LIB/remote.py" "$@" ;;', f.read())


if __name__ == "__main__":
    unittest.main()

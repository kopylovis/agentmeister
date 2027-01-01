import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from unittest.mock import patch

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
import browse  # noqa: E402

STATE = {"configured": True, "running": True, "port": 17890, "exit": "KZ", "blocked": False,
         "subscriptions": [
             {"name": "main", "port": 17892, "country": "KZ", "exit": "KZ", "blocked": False},
             {"name": "work", "port": 17893, "country": "SE", "exit": "SE", "blocked": False},
             {"name": "nl", "port": 17894, "country": "NL", "exit": None, "blocked": True}]}


class Opener:
    def __init__(self, code=0):
        self.code, self.links = code, []

    def __call__(self, link):
        self.links.append(link)
        return type("R", (), {"returncode": self.code, "stderr": "boom"})()

    def query(self):
        return dict(urllib.parse.parse_qsl(urllib.parse.urlsplit(self.links[-1]).query, keep_blank_values=True))


class Browse(unittest.TestCase):
    def run_browse(self, url=None, via=None, chrome=False, env=None, state=STATE):
        opener = Opener()
        text = browse.browse(url, via, chrome, state=state, env=env or {}, opener=opener)
        return text, opener

    def test_no_url_opens_start_page_on_the_browser_subscription(self):
        text, opener = self.run_browse()
        self.assertTrue(opener.links[0].startswith("agentmeister://browse?"))
        self.assertEqual(opener.query(), {"url": "", "tab": "", "via": "main"})
        self.assertIn("17892", text)
        self.assertIn("KZ", text)

    def test_the_browser_never_takes_the_cascade(self):
        cases = ((None, "main", {}), ("vps", "work", {"defaultSubscription": "work"}), ("ask", "main", {}), ("direct", "main", {}),
                 ("vps:work", "work", {}), ("vps:gone", "main", {}), (None, "work", {"defaultSubscription": "work"}))
        for own, name, extra in cases:
            state = dict(STATE, routes={"browser": own} if own else {}, **extra)
            for kwargs in ({}, {"via": "cascade"}, {"env": {"MNRH_PROXY": "17890"}}):
                with self.subTest(own=own, kwargs=kwargs):
                    self.assertEqual(self.run_browse(state=state, **kwargs)[1].query()["via"], name)
        # a session on one subscription keeps it
        self.assertEqual(self.run_browse(env={"MNRH_PROXY": "17893"}, state=dict(STATE, routes={"browser": "vps:main"}))[1].query()["via"], "work")

    def test_session_route_comes_from_https_proxy(self):
        env = {"HTTPS_PROXY": "http://127.0.0.1:17893", "AGENTMEISTER_TAB": "ABC"}
        text, opener = self.run_browse("github.com/login", env=env)
        q = opener.query()
        self.assertEqual(q["via"], "work")
        self.assertEqual(q["url"], "https://github.com/login")
        self.assertEqual(q["tab"], "abc")
        self.assertIn("SE", text)

    def test_session_port_prefers_mnrh_proxy_and_ignores_the_meter(self):
        meter = "http://am:secret@127.0.0.1:51751"
        self.assertEqual(browse.session_port({"MNRH_PROXY": "17893", "HTTPS_PROXY": meter}), 17893)
        # a direct tab: HTTPS_PROXY is the traffic meter, not mihomo
        self.assertIsNone(browse.session_port({"HTTPS_PROXY": meter, "AGENTMEISTER_METER_PORT": "51751"}))
        self.assertEqual(browse.session_port({"HTTPS_PROXY": "http://u:p@127.0.0.1:17893/"}), 17893)
        self.assertIsNone(browse.session_port({"MNRH_PROXY": "junk"}))
        _, opener = self.run_browse(env={"MNRH_PROXY": "17893", "HTTPS_PROXY": meter})
        self.assertEqual(opener.query()["via"], "work")

    def test_explicit_via_and_chrome(self):
        _, opener = self.run_browse("https://example.com/a?b=1&c=2", via="main", chrome=True,
                                    env={"HTTPS_PROXY": "http://127.0.0.1:17893"})
        q = opener.query()
        self.assertEqual((q["via"], q["place"], q["url"]), ("main", "chrome", "https://example.com/a?b=1&c=2"))

    def test_host_with_port_is_an_address(self):
        _, opener = self.run_browse("localhost:8080/x")
        self.assertEqual(opener.query()["url"], "https://localhost:8080/x")

    def test_never_asks_for_direct(self):
        _, opener = self.run_browse("example.com")
        self.assertNotIn("direct", opener.query())

    def test_refusals(self):
        for kwargs in ({"via": "nl"}, {"via": "nope"}, {"url": "ftp://example.com"}, {"url": "javascript:alert(1)"}, {"url": "mailto:a@b.c"},
                       {"state": {"configured": False}},
                       {"state": dict(STATE, routes={"browser": "vps:nl"})}):
            with self.subTest(kwargs=kwargs), self.assertRaises(browse.BrowseError):
                self.run_browse(**kwargs)

    def test_stray_bracket_is_not_an_address(self):
        import bark_channel
        import ntfy_channel
        import webhook_channel
        for url in ("http://[abc", "https://a]b/", "https://example.com]", "example.com]", "https://example.com:x"):
            with self.subTest(url), self.assertRaises(browse.BrowseError):
                browse.address(url)
        for url in ("http://[abc", "https://example.com]"):
            self.assertFalse(ntfy_channel.valid_server(url) or webhook_channel.valid(url))
            self.assertEqual(bark_channel.parse_key(url), (None, ""))
            with patch.object(bark_channel, "configured", return_value=True), patch("builtins.print"), \
                    patch.object(bark_channel, "write_config") as write:
                self.assertEqual(bark_channel.main(["server", url]), 2)
            write.assert_not_called()
        for url in ("https://example.com/x]", "https://example.com)", "http://[::1]:8080/"):
            self.assertEqual(browse.address(url), url)
        with patch("sys.stderr"), patch("sys.stdout"):
            self.assertEqual(browse.main(["https://example.com]"]), 1)

    def test_single_subscription_has_no_choice(self):
        state = dict(STATE, subscriptions=[{"name": "main", "port": None, "blocked": False}])
        with self.assertRaises(browse.BrowseError):
            self.run_browse(via="main", state=state)
        _, opener = self.run_browse(state=state)
        self.assertEqual(opener.query()["via"], "cascade")

    def test_open_failure_is_reported(self):
        with self.assertRaises(browse.BrowseError):
            browse.browse(None, None, False, state=STATE, env={}, opener=Opener(code=1))

    def strict_browse(self, answer, url="example.com", **kwargs):
        seen = []
        opener = Opener()
        env = {"MNRH_PROXY_STRICT": "1", "MNRH_PROXY": "17893", "AGENTMEISTER_TAB": "ABC"}
        text = browse.browse(url, state=STATE, env=env, opener=opener, asker=lambda r: (seen.append(r), answer)[1], **kwargs)
        self.assertEqual(opener.links, [])  # open строгой сессии закрыт
        return text, seen[0]

    def test_strict_session_asks_the_app_by_file(self):
        text, request = self.strict_browse({"ok": True}, chrome=True)
        self.assertEqual(request, {"agent": "browser", "url": "https://example.com", "place": "chrome", "from": "abc",
                                   "via": "work"})
        self.assertIn("work", text)
        # старое приложение не примет запрос за вкладку Claude: у нее path
        self.assertNotIn("path", request)
        _, request = self.strict_browse({"ok": True}, url=None, via="cascade")
        self.assertEqual((request["url"], request["via"], request["place"]), ("", "main", "builtin"))

    def test_strict_session_reports_silence_and_refusal(self):
        for answer, word in ((None, "главное окно"), ({"ok": False, "error": "bad request"}, "обнови"),
                             ({"ok": False, "error": "there's no such subscription"}, "subscription")):
            with self.subTest(answer=answer), self.assertRaisesRegex(browse.BrowseError, word):
                self.strict_browse(answer)

    def test_request_goes_through_the_open_folder(self):
        import claude_open
        with tempfile.TemporaryDirectory() as folder:
            def app():
                for _ in range(200):
                    names = [n for n in os.listdir(folder) if n.endswith(".json")]
                    if names:
                        path = os.path.join(folder, names[0])
                        with open(path) as f:
                            seen.append(json.load(f))
                        os.remove(path)
                        with open(path[:-5] + ".reply.json", "w") as f:
                            f.write('{"ok": true}')
                        return
                    time.sleep(0.02)
            seen = []
            thread = threading.Thread(target=app)
            thread.start()
            # запрос не требует вкладки приложения: строгая сессия бывает и в iTerm2
            with patch.object(claude_open, "APP_OPEN_DIR", folder), patch.dict(os.environ, {}, clear=True):
                browse.ask_app(browse.app_request("https://example.com", None, "auto", {}))
            thread.join()
            self.assertEqual(os.listdir(folder), [])
        self.assertEqual((seen[0]["agent"], seen[0]["url"], seen[0]["place"]), ("browser", "https://example.com", "auto"))
        self.assertNotIn("via", seen[0])
        self.assertIn("at", seen[0])

    def test_helper_passes_only_web_links(self):
        seen = []
        ok = lambda r: (seen.append(r), {"ok": True})[1]
        with patch.dict(os.environ, {"MNRH_PROXY_STRICT": "1", "AGENTMEISTER_TAB": "ABC"}), patch("sys.stderr"):
            self.assertEqual(browse.agent(["https://auth.example.com/?a=1&b=2"], ok), 0)
            self.assertEqual(browse.agent(["file:///etc/passwd"], ok), 1)
            self.assertEqual(browse.agent(["https://example.com"], lambda r: None), 1)
        self.assertEqual(seen, [{"agent": "browser", "url": "https://auth.example.com/?a=1&b=2", "place": "auto", "from": "abc"}])

    def test_mcp_handle_checks_place(self):
        text, err = browse.handle({"place": "safari"})
        self.assertTrue(err)
        self.assertIn("chrome", text)

    def test_cli_rejects_unknown_flags(self):
        self.assertEqual(browse.main(["--direct"]), 2)
        self.assertEqual(browse.main(["a.com", "b.com"]), 2)


if __name__ == "__main__":
    unittest.main()

import os
import sys
import unittest
import urllib.parse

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

    def test_no_url_opens_start_page_on_cascade(self):
        text, opener = self.run_browse()
        self.assertTrue(opener.links[0].startswith("agentmeister://browse?"))
        self.assertEqual(opener.query(), {"url": "", "tab": "", "via": "cascade"})
        self.assertIn("17890", text)
        self.assertIn("KZ", text)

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
                       {"state": dict(STATE, blocked=True)}):
            with self.subTest(kwargs=kwargs), self.assertRaises(browse.BrowseError):
                self.run_browse(**kwargs)

    def test_single_subscription_has_only_cascade(self):
        state = dict(STATE, subscriptions=[{"name": "main", "port": None, "blocked": False}])
        with self.assertRaises(browse.BrowseError):
            self.run_browse(via="main", state=state)
        _, opener = self.run_browse(state=state)
        self.assertEqual(opener.query()["via"], "cascade")

    def test_open_failure_is_reported(self):
        with self.assertRaises(browse.BrowseError):
            browse.browse(None, None, False, state=STATE, env={}, opener=Opener(code=1))

    def test_mcp_handle_checks_place(self):
        text, err = browse.handle({"place": "safari"})
        self.assertTrue(err)
        self.assertIn("chrome", text)

    def test_cli_rejects_unknown_flags(self):
        self.assertEqual(browse.main(["--direct"]), 2)
        self.assertEqual(browse.main(["a.com", "b.com"]), 2)


if __name__ == "__main__":
    unittest.main()
